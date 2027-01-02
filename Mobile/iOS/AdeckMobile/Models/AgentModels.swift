import Foundation

enum RemoteAgentStatus: String, Codable, Sendable {
    case idle
    case processing
    case running
    case waitingApproval = "waiting_approval"
    case waitingQuestion = "waiting_question"

    var isActive: Bool { self != .idle }
    var needsAttention: Bool { self == .waitingApproval || self == .waitingQuestion }
}

struct RemoteAgentMessage: Codable, Sendable, Equatable {
    let is_user: Bool
    let text: String
}

struct AgentDetailPresentationState: Equatable {
    private(set) var displayedAgent: RemoteAgent?
    private(set) var isDisconnected = false

    init(liveAgent: RemoteAgent? = nil) {
        displayedAgent = liveAgent
    }

    mutating func reconcile(liveAgent: RemoteAgent?) {
        if let liveAgent {
            displayedAgent = liveAgent
            isDisconnected = false
        } else if displayedAgent != nil {
            isDisconnected = true
        }
    }

    /// Immediately clears displayed conversation fields after a local `/clear`,
    /// `/new`, or `/reset` delivery so provisional live-tail messages do not
    /// linger while awaiting the host's refreshed snapshot.
    mutating func clearDisplayedConversationFields() {
        guard let current = displayedAgent else { return }
        displayedAgent = current.clearedForConversationReset()
    }
}

struct RemoteHostQueuedItem: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let preview: String
    let mode: String?
}

struct RemoteAgent: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let session_id: String
    let device_id: String
    let source: String
    let display_name: String
    let title: String
    let cwd: String?
    let status: RemoteAgentStatus
    let terminal_id: String?
    let foreground_pid: Int
    let agent_pid: Int
    let current_tool: String?
    let tool_description: String?
    let last_user_prompt: String?
    let last_assistant_message: String?
    let messages: [RemoteAgentMessage]?
    let last_activity: String
    let prompt_submitted_at: String?
    let interrupted: Bool
    let is_remote: Bool?
    let remote_host_id: String?
    let remote_host_name: String?
    let model: String?
    let reasoning_effort: String?
    let permission_mode: String?
    let provider_id: String?
    let provider_name: String?
    let origin: String?
    let hook_session_id: String?
    let provider_session_id: String?
    let transcript_path: String?
    let conversation_generation: Int?
    let conversation_cleared: Bool?
    let pending_launch: Bool?
    let supports_native_steer: Bool?
    let supports_terminal_queue: Bool?
    let supports_terminal_queue_promote: Bool?
    let host_queued_count: Int?
    let host_queued_items: [RemoteHostQueuedItem]?
    let host_queue_block_reason: String?
    let host_queue_block_detail: String?
    let host_queue_can_dismiss_overlay: Bool?

    init(
        id: String,
        session_id: String,
        device_id: String,
        source: String,
        display_name: String,
        title: String,
        cwd: String?,
        status: RemoteAgentStatus,
        terminal_id: String?,
        foreground_pid: Int,
        agent_pid: Int,
        current_tool: String?,
        tool_description: String?,
        last_user_prompt: String?,
        last_assistant_message: String?,
        messages: [RemoteAgentMessage]?,
        last_activity: String,
        prompt_submitted_at: String? = nil,
        interrupted: Bool,
        is_remote: Bool? = nil,
        remote_host_id: String? = nil,
        remote_host_name: String? = nil,
        model: String? = nil,
        reasoning_effort: String? = nil,
        permission_mode: String? = nil,
        provider_id: String? = nil,
        provider_name: String? = nil,
        origin: String? = nil,
        hook_session_id: String? = nil,
        provider_session_id: String? = nil,
        transcript_path: String? = nil,
        conversation_generation: Int? = nil,
        conversation_cleared: Bool? = nil,
        pending_launch: Bool? = nil,
        supports_native_steer: Bool? = nil,
        supports_terminal_queue: Bool? = nil,
        supports_terminal_queue_promote: Bool? = nil,
        host_queued_count: Int? = nil,
        host_queued_items: [RemoteHostQueuedItem]? = nil,
        host_queue_block_reason: String? = nil,
        host_queue_block_detail: String? = nil,
        host_queue_can_dismiss_overlay: Bool? = nil
    ) {
        self.id = id
        self.session_id = session_id
        self.device_id = device_id
        self.source = source
        self.display_name = display_name
        self.title = title
        self.cwd = cwd
        self.status = status
        self.terminal_id = terminal_id
        self.foreground_pid = foreground_pid
        self.agent_pid = agent_pid
        self.current_tool = current_tool
        self.tool_description = tool_description
        self.last_user_prompt = last_user_prompt
        self.last_assistant_message = last_assistant_message
        self.messages = messages
        self.last_activity = last_activity
        self.prompt_submitted_at = prompt_submitted_at
        self.interrupted = interrupted
        self.is_remote = is_remote
        self.remote_host_id = remote_host_id
        self.remote_host_name = remote_host_name
        self.model = model
        self.reasoning_effort = reasoning_effort
        self.permission_mode = permission_mode
        self.provider_id = provider_id
        self.provider_name = provider_name
        self.origin = origin
        self.hook_session_id = hook_session_id
        self.provider_session_id = provider_session_id
        self.transcript_path = transcript_path
        self.conversation_generation = conversation_generation
        self.conversation_cleared = conversation_cleared
        self.pending_launch = pending_launch
        self.supports_native_steer = supports_native_steer
        self.supports_terminal_queue = supports_terminal_queue
        self.supports_terminal_queue_promote = supports_terminal_queue_promote
        self.host_queued_count = host_queued_count
        self.host_queued_items = host_queued_items
        self.host_queue_block_reason = host_queue_block_reason
        self.host_queue_block_detail = host_queue_block_detail
        self.host_queue_can_dismiss_overlay = host_queue_can_dismiss_overlay
    }

    var isRemote: Bool { is_remote == true }
    var isMountedProxy: Bool { origin == "mounted" }

    /// Canonical stable timestamp string used for fixed left-sidebar sorting:
    /// prefers `prompt_submitted_at` (aligned with Mac `SessionSnapshot.promptOrderTimestamp`),
    /// falling back to `last_activity` when connected to an older host.
    var effectivePromptSubmittedAt: String {
        if let promptAt = nonempty(prompt_submitted_at) {
            return promptAt
        }
        return last_activity
    }

    var promptOrderDate: Date {
        Self.parseISO8601Date(effectivePromptSubmittedAt)
            ?? Self.parseISO8601Date(last_activity)
            ?? .distantPast
    }

    private enum FastISO8601Result {
        case parsed(Date)
        case invalid
        case unrecognized
    }

    static func parseISO8601Date(_ raw: String) -> Date? {
        switch fastParseISO8601Date(raw) {
        case .parsed(let date):
            return date
        case .invalid:
            return nil
        case .unrecognized:
            break
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let date = try? Date(trimmed, strategy: .iso8601.year().month().day().time(includingFractionalSeconds: true).timeZone(separator: .omitted)) {
            return date
        }
        if let date = try? Date(trimmed, strategy: .iso8601) {
            return date
        }
        return nil
    }

    /// Allocation-free UTF-8 fast path for standard ISO-8601 timestamps
    /// (`YYYY-MM-DD[T| ]HH:MM:SS[.fff][Z|±HH:MM|±HHMM]`), avoiding
    /// `Date.ISO8601FormatStyle` / `ISO8601DateFormatter` overhead in hot sorting loops.
    private static func fastParseISO8601Date(_ raw: String) -> FastISO8601Result {
        let utf8 = raw.utf8
        var idx = utf8.startIndex
        var end = utf8.endIndex

        while idx < end, isASCIIWhitespace(utf8[idx]) {
            idx = utf8.index(after: idx)
        }
        while end > idx {
            let prev = utf8.index(before: end)
            if isASCIIWhitespace(utf8[prev]) {
                end = prev
            } else {
                break
            }
        }

        if idx == end { return .invalid }

        // Minimum valid timestamp: "YYYY-MM-DDTHH:MM:SSZ" (20 bytes)
        guard utf8.distance(from: idx, to: end) >= 20 else { return .unrecognized }

        @inline(__always)
        func readDigits(_ count: Int) -> Int? {
            var value = 0
            for _ in 0..<count {
                guard idx < end else { return nil }
                let byte = utf8[idx]
                guard byte >= 48 && byte <= 57 else { return nil }
                value = value * 10 + Int(byte - 48)
                idx = utf8.index(after: idx)
            }
            return value
        }

        @inline(__always)
        func consume(_ expected: UInt8) -> Bool {
            guard idx < end, utf8[idx] == expected else { return false }
            idx = utf8.index(after: idx)
            return true
        }

        guard let year = readDigits(4),
              consume(45), // '-'
              let month = readDigits(2),
              consume(45), // '-'
              let day = readDigits(2) else {
            return .unrecognized
        }

        guard idx < end else { return .unrecognized }
        let sep = utf8[idx]
        guard sep == 84 || sep == 116 || sep == 32 else { return .unrecognized } // 'T', 't', ' '
        idx = utf8.index(after: idx)

        guard let hour = readDigits(2),
              consume(58), // ':'
              let minute = readDigits(2),
              consume(58), // ':'
              let second = readDigits(2) else {
            return .unrecognized
        }

        guard (1...12).contains(month),
              day >= 1 && day <= maxDaysInMonth(year: year, month: month),
              (0...23).contains(hour),
              (0...59).contains(minute),
              (0...60).contains(second) else {
            return .invalid
        }

        var fractionalSeconds: Double = 0
        if idx < end, utf8[idx] == 46 { // '.'
            idx = utf8.index(after: idx)
            var scale: Double = 0.1
            var digitCount = 0
            while idx < end {
                let byte = utf8[idx]
                guard byte >= 48 && byte <= 57 else { break }
                if digitCount < 9 {
                    fractionalSeconds += Double(byte - 48) * scale
                    scale *= 0.1
                }
                digitCount += 1
                idx = utf8.index(after: idx)
            }
            guard digitCount > 0 else { return .invalid }
        }

        guard idx < end else { return .unrecognized }
        let tzByte = utf8[idx]
        let tzOffsetSeconds: Int
        if tzByte == 90 || tzByte == 122 { // 'Z' or 'z'
            idx = utf8.index(after: idx)
            tzOffsetSeconds = 0
        } else if tzByte == 43 || tzByte == 45 { // '+' or '-'
            let sign = tzByte == 43 ? 1 : -1
            idx = utf8.index(after: idx)
            guard let tzHour = readDigits(2), (0...23).contains(tzHour) else { return .invalid }
            let tzMinute: Int
            if idx == end {
                tzMinute = 0
            } else {
                if utf8[idx] == 58 { // ':'
                    idx = utf8.index(after: idx)
                }
                guard let parsedMinute = readDigits(2), (0...59).contains(parsedMinute) else { return .invalid }
                tzMinute = parsedMinute
            }
            tzOffsetSeconds = sign * (tzHour * 3600 + tzMinute * 60)
        } else {
            return .unrecognized
        }

        guard idx == end else { return .unrecognized }

        let days = daysFromCivil(year: year, month: month, day: day)
        let wholeSeconds = days * 86_400 + Int64(hour * 3_600 + minute * 60 + second - tzOffsetSeconds)
        return .parsed(Date(timeIntervalSince1970: Double(wholeSeconds) + fractionalSeconds))
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 10 || byte == 13
    }

    @inline(__always)
    private static func isLeapYear(_ year: Int) -> Bool {
        (year % 4 == 0 && year % 100 != 0) || (year % 400 == 0)
    }

    @inline(__always)
    private static func maxDaysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: 31
        case 4, 6, 9, 11: 30
        case 2: isLeapYear(year) ? 29 : 28
        default: 0
        }
    }

    /// Howard Hinnant's proleptic Gregorian civil-to-days algorithm (days since 1970-01-01).
    @inline(__always)
    private static func daysFromCivil(year: Int, month: Int, day: Int) -> Int64 {
        let y = Int64(year - (month <= 2 ? 1 : 0))
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let mp = Int64(month + (month > 2 ? -3 : 9))
        let doy = (153 * mp + 2) / 5 + Int64(day) - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    /// Zero-intermediate-allocation pure-integer UTC ISO-8601 formatter
    /// (`YYYY-MM-DDTHH:MM:SSZ`) using Hinnant's `civilFromDays` inverse,
    /// avoiding `Date.ISO8601Format()` overhead when materializing up to 1,500
    /// archived history records.
    static func fastISO8601String(unixSeconds: Int64) -> String {
        guard unixSeconds >= 0 else { return "" }
        let days = unixSeconds / 86_400
        let secOfDay = Int(unixSeconds - days * 86_400)
        let hour = secOfDay / 3_600
        let rem = secOfDay - hour * 3_600
        let minute = rem / 60
        let second = rem - minute * 60

        let z = days + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        var y = Int(yoe + era * 400)
        let doy = Int(doe - (365 * yoe + yoe / 4 - yoe / 100))
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp + (mp < 10 ? 3 : -9)
        if month <= 2 { y += 1 }

        return String(unsafeUninitializedCapacity: 20) { buf in
            let p = buf.baseAddress!
            let yHigh = y / 100
            let yLow = y - yHigh * 100
            p[0] = UInt8(0x30 &+ (yHigh / 10))
            p[1] = UInt8(0x30 &+ (yHigh % 10))
            p[2] = UInt8(0x30 &+ (yLow / 10))
            p[3] = UInt8(0x30 &+ (yLow % 10))
            p[4] = 0x2D // '-'
            p[5] = UInt8(0x30 &+ (month / 10))
            p[6] = UInt8(0x30 &+ (month % 10))
            p[7] = 0x2D // '-'
            p[8] = UInt8(0x30 &+ (day / 10))
            p[9] = UInt8(0x30 &+ (day % 10))
            p[10] = 0x54 // 'T'
            p[11] = UInt8(0x30 &+ (hour / 10))
            p[12] = UInt8(0x30 &+ (hour % 10))
            p[13] = 0x3A // ':'
            p[14] = UInt8(0x30 &+ (minute / 10))
            p[15] = UInt8(0x30 &+ (minute % 10))
            p[16] = 0x3A // ':'
            p[17] = UInt8(0x30 &+ (second / 10))
            p[18] = UInt8(0x30 &+ (second % 10))
            p[19] = 0x5A // 'Z'
            return 20
        }
    }

    /// Stable descending prompt-time ordering: newer user prompts appear first and
    /// earlier user prompts appear later, never jumping on status flips or live output.
    static func compareByStablePromptOrder(_ lhs: RemoteAgent, _ rhs: RemoteAgent) -> Bool {
        let lhsDate = lhs.promptOrderDate
        let rhsDate = rhs.promptOrderDate
        if lhsDate != rhsDate {
            return lhsDate > rhsDate
        }
        if lhs.effectivePromptSubmittedAt != rhs.effectivePromptSubmittedAt {
            return lhs.effectivePromptSubmittedAt > rhs.effectivePromptSubmittedAt
        }
        return lhs.id < rhs.id
    }

    func withPromptSubmittedAt(_ promptSubmittedAt: String?) -> RemoteAgent {
        guard promptSubmittedAt != prompt_submitted_at else { return self }
        return RemoteAgent(
            id: id,
            session_id: session_id,
            device_id: device_id,
            source: source,
            display_name: display_name,
            title: title,
            cwd: cwd,
            status: status,
            terminal_id: terminal_id,
            foreground_pid: foreground_pid,
            agent_pid: agent_pid,
            current_tool: current_tool,
            tool_description: tool_description,
            last_user_prompt: last_user_prompt,
            last_assistant_message: last_assistant_message,
            messages: messages,
            last_activity: last_activity,
            prompt_submitted_at: promptSubmittedAt,
            interrupted: interrupted,
            is_remote: is_remote,
            remote_host_id: remote_host_id,
            remote_host_name: remote_host_name,
            model: model,
            reasoning_effort: reasoning_effort,
            permission_mode: permission_mode,
            provider_id: provider_id,
            provider_name: provider_name,
            origin: origin,
            hook_session_id: hook_session_id,
            provider_session_id: provider_session_id,
            transcript_path: transcript_path,
            conversation_generation: conversation_generation,
            conversation_cleared: conversation_cleared,
            pending_launch: pending_launch,
            supports_native_steer: supports_native_steer,
            supports_terminal_queue: supports_terminal_queue,
            supports_terminal_queue_promote: supports_terminal_queue_promote,
            host_queued_count: host_queued_count,
            host_queued_items: host_queued_items,
            host_queue_block_reason: host_queue_block_reason,
            host_queue_block_detail: host_queue_block_detail,
            host_queue_can_dismiss_overlay: host_queue_can_dismiss_overlay
        )
    }

    /// Returns an ended/historical snapshot of this agent (idle status, detached
    /// from live terminal/PIDs) used when a session seen executing during the
    /// current app run leaves the live snapshot before history sync catches up.
    func asEndedSnapshot() -> RemoteAgent {
        RemoteAgent(
            id: id,
            session_id: session_id,
            device_id: device_id,
            source: source,
            display_name: display_name,
            title: title,
            cwd: cwd,
            status: .idle,
            terminal_id: nil,
            foreground_pid: 0,
            agent_pid: 0,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: last_user_prompt,
            last_assistant_message: last_assistant_message,
            messages: messages,
            last_activity: last_activity,
            prompt_submitted_at: prompt_submitted_at,
            interrupted: interrupted,
            is_remote: is_remote,
            remote_host_id: remote_host_id,
            remote_host_name: remote_host_name,
            model: model,
            reasoning_effort: reasoning_effort,
            permission_mode: permission_mode,
            provider_id: provider_id,
            provider_name: provider_name,
            origin: origin,
            hook_session_id: hook_session_id,
            provider_session_id: provider_session_id,
            transcript_path: transcript_path,
            pending_launch: nil,
            supports_native_steer: supports_native_steer,
            supports_terminal_queue: supports_terminal_queue,
            supports_terminal_queue_promote: supports_terminal_queue_promote,
            host_queued_count: nil,
            host_queued_items: nil,
            host_queue_block_reason: nil,
            host_queue_block_detail: nil,
            host_queue_can_dismiss_overlay: nil
        )
    }

    var hasPendingLaunch: Bool { pending_launch == true }
    var isConversationCleared: Bool { conversation_cleared == true }
    var effectiveConversationGeneration: Int { conversation_generation ?? 0 }

    /// Returns a copy with all conversation-scoped transcript/preview bindings
    /// cleared and its conversation generation bumped for frame-0 `/clear` UI.
    func clearedForConversationReset() -> RemoteAgent {
        RemoteAgent(
            id: id,
            session_id: session_id,
            device_id: device_id,
            source: source,
            display_name: display_name,
            title: display_name,
            cwd: cwd,
            status: .idle,
            terminal_id: terminal_id,
            foreground_pid: foreground_pid,
            agent_pid: agent_pid,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: nil,
            last_assistant_message: nil,
            messages: [],
            last_activity: last_activity,
            prompt_submitted_at: prompt_submitted_at,
            interrupted: false,
            is_remote: is_remote,
            remote_host_id: remote_host_id,
            remote_host_name: remote_host_name,
            model: model,
            reasoning_effort: reasoning_effort,
            permission_mode: permission_mode,
            provider_id: provider_id,
            provider_name: provider_name,
            origin: origin,
            hook_session_id: nil,
            provider_session_id: nil,
            transcript_path: nil,
            conversation_generation: effectiveConversationGeneration + 1,
            conversation_cleared: true,
            pending_launch: pending_launch,
            supports_native_steer: supports_native_steer,
            supports_terminal_queue: supports_terminal_queue,
            supports_terminal_queue_promote: supports_terminal_queue_promote,
            host_queued_count: host_queued_count,
            host_queued_items: host_queued_items,
            host_queue_block_reason: host_queue_block_reason,
            host_queue_block_detail: host_queue_block_detail,
            host_queue_can_dismiss_overlay: host_queue_can_dismiss_overlay
        )
    }
    var hostQueuedItems: [RemoteHostQueuedItem] { host_queued_items ?? [] }
    var canDismissHostOverlay: Bool {
        host_queue_can_dismiss_overlay == true && !hostQueuedItems.isEmpty
    }
    var supportsNativeSteerEffective: Bool {
        if let explicit = supports_native_steer {
            return explicit
        }
        return CodexMobileAgentCapabilities.forAgent(source).supportsNativeSteer
    }

    var supportsTerminalQueuePromoteEffective: Bool {
        if let explicit = supports_terminal_queue_promote {
            return explicit
        }
        guard supportsNativeSteerEffective else { return false }
        let normalized = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["agy", "antigravity", "antigravity-cli", "google-antigravity", "googleantigravity"].contains(normalized)
    }

    /// Real provider-level conversation ID that can be passed to `resume_session_id`
    /// (excludes synthetic surface/OSC routing placeholders).
    var resumableSessionID: String? {
        for candidate in [provider_session_id, hook_session_id] {
            guard let trimmed = nonempty(candidate) else { continue }
            let lowered = trimmed.lowercased()
            if lowered == "default"
                || Self.syntheticSessionIDPrefixes.contains(where: { lowered.hasPrefix($0) }) {
                continue
            }
            return trimmed
        }
        return nil
    }

    /// True when this session has a workspace directory, a non-synthetic provider
    /// session ID, and belongs to an Agent CLI that supports session resume.
    var supportsRemoteResume: Bool {
        guard !isRemote,
              nonempty(cwd) != nil,
              resumableSessionID != nil,
              let canonicalID = Self.canonicalCatalogAgentID(for: source) else {
            return false
        }
        return Self.supportsSessionResume(agentID: canonicalID)
    }

    /// Maps a live snapshot `source` (or alias) to the canonical Agent ID used by
    /// `ALAgentCatalog` and `agents.sessions` / `agents.action(launch)`.
    static func canonicalCatalogAgentID(
        for rawSource: String,
        in catalog: RemoteAgentCatalog? = nil
    ) -> String? {
        let trimmed = rawSource.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowered = trimmed.lowercased()

        let mapped: String
        switch lowered {
        case "claude", "claude-code":
            mapped = "claude"
        case "codex":
            mapped = "codex"
        case "cursor", "cursor-cli", "cursor-agent":
            mapped = "cursor"
        case "traecli", "trae", "traex", "traecn":
            mapped = "traeCli"
        case "agy", "antigravity", "antigravity-cli", "google-antigravity", "googleantigravity":
            mapped = "agy"
        case "opencode", "open-code":
            mapped = "openCode"
        case "gemini", "gemini-cli":
            mapped = "gemini"
        default:
            mapped = trimmed
        }

        if let catalog {
            if let exact = catalog.agents.first(where: {
                $0.id.caseInsensitiveCompare(mapped) == .orderedSame
                    || $0.id.caseInsensitiveCompare(trimmed) == .orderedSame
            }) {
                return exact.id
            }
        }
        return mapped
    }

    /// Returns `true` when the given catalog/source Agent ID supports `--resume` / `resume`.
    static func supportsSessionResume(agentID: String) -> Bool {
        switch agentID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude", "claude-code",
             "codex",
             "cursor", "cursor-cli", "cursor-agent",
             "traecli", "trae", "traex", "traecn",
             "agy", "antigravity", "antigravity-cli", "google-antigravity", "googleantigravity",
             "opencode", "open-code":
            return true
        default:
            return false
        }
    }

    var workspaceName: String {
        guard let cwd = nonempty(cwd) else { return "" }
        let name = URL(fileURLWithPath: cwd).lastPathComponent
        return name.isEmpty ? cwd : name
    }

    var remoteHostLabel: String? {
        guard isRemote else { return nil }
        if let name = nonempty(remote_host_name) { return name }
        return nonempty(remote_host_id)
    }

    var conversationMessages: [RemoteAgentMessage] {
        if let messages, !messages.isEmpty { return messages }
        return [
            last_user_prompt.map { RemoteAgentMessage(is_user: true, text: $0) },
            last_assistant_message.map { RemoteAgentMessage(is_user: false, text: $0) }
        ].compactMap { $0 }
    }

    var taskSummary: String {
        nonempty(last_user_prompt)
            ?? conversationMessages.last(where: \.is_user).flatMap { nonempty($0.text) }
            ?? nonempty(title)
            ?? display_name
    }

    var recentProgressSummary: String? {
        nonempty(last_assistant_message)
            ?? conversationMessages.last(where: { !$0.is_user }).flatMap { nonempty($0.text) }
            ?? nonempty(tool_description)
            ?? nonempty(current_tool)
    }

    var currentActivitySummary: String? {
        nonempty(tool_description) ?? nonempty(current_tool)
    }

    private func nonempty(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static let syntheticSessionIDPrefixes = [
        "osc7501:",
        "live-surface:",
        "live:",
        "codexapp:",
    ]

    private static let placeholderLogicalTitles: Set<String> = [
        "",
        "👻",
        "terminal",
        "adeck",
    ]

    private var normalizedSource: String {
        let raw = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch raw {
        case "claude-code":
            return "claude"
        case "antigravity", "antigravity-cli", "google-antigravity":
            return "agy"
        case "cursor-cli", "cursor-agent":
            return "cursor"
        case "trae", "traex", "traecn":
            return "traecli"
        case "open-code":
            return "opencode"
        case "gemini-cli":
            return "gemini"
        default:
            return raw
        }
    }

    private var normalizedCwd: String? {
        guard var path = nonempty(cwd) else { return nil }
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        return path
    }

    /// Canonical non-ephemeral identifiers (real provider conversation ID, non-synthetic
    /// hook session ID, and transcript file path) that survive macOS restarts where the
    /// live routing `session_id` UUID is regenerated.
    var stableIdentityTokens: Set<String> {
        var tokens = Set<String>()
        let src = normalizedSource

        func addProviderID(_ raw: String?) {
            guard let trimmed = nonempty(raw) else { return }
            let lowered = trimmed.lowercased()
            if lowered == "default" || Self.syntheticSessionIDPrefixes.contains(where: { lowered.hasPrefix($0) }) {
                return
            }
            tokens.insert("sid:\(src):\(lowered)")
        }

        addProviderID(provider_session_id)
        addProviderID(hook_session_id)

        if var path = nonempty(transcript_path) {
            while path.count > 1 && path.hasSuffix("/") {
                path.removeLast()
            }
            tokens.insert("transcript:\(path)")
        }
        return tokens
    }

    private var logicalTitleKey: String? {
        let normalizedDir = normalizedCwd?.lowercased()
        let lowerDisplay = display_name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if let rawTitle = nonempty(title) {
            var cleaned = rawTitle
            while cleaned.count > 1 && cleaned.hasSuffix("/") {
                cleaned.removeLast()
            }
            let lowered = cleaned.lowercased()
            if let normalizedDir, lowered == normalizedDir {
                return "__empty_workspace__"
            }
            if !Self.placeholderLogicalTitles.contains(lowered), lowered != lowerDisplay {
                return lowered
            }
        }

        if let prompt = normalizedPromptKey {
            return prompt
        }

        if normalizedDir != nil {
            return "__empty_workspace__"
        }
        return nil
    }

    private var normalizedPromptKey: String? {
        let raw = nonempty(last_user_prompt)
            ?? conversationMessages.last(where: \.is_user).flatMap { nonempty($0.text) }
        guard let raw else { return nil }
        let collapsed = raw
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .lowercased()
        return collapsed.isEmpty ? nil : collapsed
    }

    /// Returns `true` when `self` and `other` represent the same underlying Agent
    /// conversation on the same remote host, even if macOS regenerated the ephemeral
    /// live routing `session_id` UUID across an app restart or tab recovery.
    func representsSameLogicalSession(as other: RemoteAgent) -> Bool {
        guard device_id == other.device_id else { return false }
        if session_id == other.session_id { return true }

        let lhsIDs = stableIdentityTokens
        let rhsIDs = other.stableIdentityTokens
        if !lhsIDs.isEmpty && !rhsIDs.isEmpty {
            return !lhsIDs.isDisjoint(with: rhsIDs)
        }

        guard normalizedSource == other.normalizedSource else { return false }

        if let lhsTerminal = nonempty(terminal_id),
           let rhsTerminal = nonempty(other.terminal_id),
           lhsTerminal == rhsTerminal {
            return true
        }

        guard normalizedCwd == other.normalizedCwd else { return false }

        if let lhsTitle = logicalTitleKey,
           let rhsTitle = other.logicalTitleKey,
           lhsTitle == rhsTitle {
            return true
        }

        if let lhsPrompt = normalizedPromptKey,
           let rhsPrompt = other.normalizedPromptKey,
           lhsPrompt.count >= 6,
           lhsPrompt == rhsPrompt {
            return true
        }

        return false
    }
}

enum RemoteAgentPromptKind: String, Codable, Sendable {
    case permission
    case question
}

struct RemoteAgentPrompt: Codable, Identifiable, Sendable, Equatable {
    let id: String
    let device_id: String
    let kind: RemoteAgentPromptKind
    let session_id: String
    let agent_id: String?
    let title: String
    let detail: String
    let options: [String]
    let is_secret: Bool
}

struct RemoteAgentCatalogModel: Codable, Identifiable, Sendable, Hashable {
    let id: String
    let display_name: String
    let supported_efforts: [String]?

    init(id: String, display_name: String, supported_efforts: [String]? = nil) {
        self.id = id
        self.display_name = display_name
        self.supported_efforts = supported_efforts
    }
}

struct RemoteAgentSlashCommand: Codable, Identifiable, Sendable, Hashable {
    let name: String
    let description: String
    let inserts_space: Bool?

    var id: String { name }

    init(name: String, description: String, inserts_space: Bool? = true) {
        self.name = name
        self.description = description
        self.inserts_space = inserts_space
    }
}

struct RemoteAgentCatalogAgent: Codable, Identifiable, Sendable, Hashable {
    let id: String
    let display_name: String
    let models: [RemoteAgentCatalogModel]
    let slash_commands: [RemoteAgentSlashCommand]?

    init(
        id: String,
        display_name: String,
        models: [RemoteAgentCatalogModel],
        slash_commands: [RemoteAgentSlashCommand]? = nil
    ) {
        self.id = id
        self.display_name = display_name
        self.models = models
        self.slash_commands = slash_commands
    }
}

struct RemoteAgentCommonProjectDirectory: Codable, Sendable, Equatable, Hashable, Identifiable {
    let path: String
    let run_count: Int

    var id: String { path }
}

struct RemoteAgentSkill: Codable, Sendable, Equatable, Hashable, Identifiable {
    let name: String
    let description: String
    let scope: String
    let workspace: String?

    var id: String { [name, description, scope, workspace ?? ""].joined(separator: "\u{1f}") }

    func isAvailable(in cwd: String?) -> Bool {
        scope != "workspace" || workspace == nil || workspace == cwd
    }
}

enum RemoteQuickCommandKind: String, Codable, CaseIterable, Sendable {
    case terminal
    case prompt
}

struct RemoteQuickCommand: Codable, Sendable, Equatable, Hashable, Identifiable {
    let id: String
    let title: String
    let body: String
    let kind: RemoteQuickCommandKind
    let auto_enter: Bool
    let scope: String
    let workspace: String?

    init(
        id: String,
        title: String,
        body: String,
        kind: RemoteQuickCommandKind = .terminal,
        auto_enter: Bool = true,
        scope: String = "global",
        workspace: String? = nil
    ) {
        self.id = id
        self.title = title
        self.body = body
        self.kind = kind
        self.auto_enter = auto_enter
        self.scope = scope
        self.workspace = workspace
    }

    func isAvailable(in cwd: String?) -> Bool {
        scope != "workspace" || workspace == nil || workspace == cwd
    }

    var payload: [String: Any] {
        var dict: [String: Any] = [
            "id": id,
            "title": title,
            "body": body,
            "kind": kind.rawValue,
            "auto_enter": auto_enter,
            "scope": scope,
        ]
        if let workspace {
            dict["workspace"] = workspace
        }
        return dict
    }
}

struct RemoteAgentCatalog: Codable, Sendable, Equatable {
    let agents: [RemoteAgentCatalogAgent]
    let workspaces: [String]
    let common_project_directories: [RemoteAgentCommonProjectDirectory]
    let skills: [RemoteAgentSkill]
    let quick_commands: [RemoteQuickCommand]

    init(
        agents: [RemoteAgentCatalogAgent],
        workspaces: [String],
        common_project_directories: [RemoteAgentCommonProjectDirectory] = [],
        skills: [RemoteAgentSkill] = [],
        quick_commands: [RemoteQuickCommand] = []
    ) {
        self.agents = agents
        self.workspaces = workspaces
        self.common_project_directories = common_project_directories
        self.skills = skills
        self.quick_commands = quick_commands
    }

    private enum CodingKeys: String, CodingKey {
        case agents
        case workspaces
        case common_project_directories
        case skills
        case quick_commands
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        agents = try container.decode([RemoteAgentCatalogAgent].self, forKey: .agents)
        workspaces = try container.decode([String].self, forKey: .workspaces)
        common_project_directories = try container.decodeIfPresent(
            [RemoteAgentCommonProjectDirectory].self,
            forKey: .common_project_directories
        ) ?? []
        skills = try container.decodeIfPresent([RemoteAgentSkill].self, forKey: .skills) ?? []
        quick_commands = try container.decodeIfPresent([RemoteQuickCommand].self, forKey: .quick_commands) ?? []
    }

    static let empty = RemoteAgentCatalog(agents: [], workspaces: [])
}

enum RemoteAttachmentKind: String, Sendable, Equatable {
    case image
    case video
    case file
}

struct RemoteAgentAttachment: Sendable, Equatable {
    let filename: String
    let mediaType: String
    let data: Data
    let kind: RemoteAttachmentKind
    let uploadedRemotePath: String?
    let fileSizeBytes: UInt64

    init(
        filename: String,
        mediaType: String,
        data: Data,
        kind: RemoteAttachmentKind = .image,
        uploadedRemotePath: String? = nil,
        fileSizeBytes: UInt64? = nil
    ) {
        self.filename = filename
        self.mediaType = mediaType
        self.data = data
        self.kind = kind
        self.uploadedRemotePath = uploadedRemotePath
        self.fileSizeBytes = fileSizeBytes ?? UInt64(data.count)
    }

    static func uploaded(
        path: String,
        filename: String,
        mediaType: String,
        kind: RemoteAttachmentKind,
        fileSizeBytes: UInt64
    ) -> Self {
        Self(
            filename: filename,
            mediaType: mediaType,
            data: Data(),
            kind: kind,
            uploadedRemotePath: path,
            fileSizeBytes: fileSizeBytes
        )
    }

    var isUploadedPath: Bool {
        uploadedRemotePath != nil
    }

    var payload: [String: Any] {
        if let uploadedRemotePath {
            return [
                "kind": "uploaded_path",
                "path": uploadedRemotePath,
                "filename": filename,
                "media_type": mediaType,
            ]
        }
        return [
            "filename": filename,
            "media_type": mediaType,
            "data": data.base64EncodedString(),
        ]
    }
}

enum RemoteAttachmentPromptDefaults {
    static func defaultText(for attachments: [RemoteAgentAttachment]) -> String? {
        guard !attachments.isEmpty else { return nil }
        let kinds = Set(attachments.map(\.kind))
        if kinds == [.image] {
            return String(localized: "Please inspect the attached image.")
        }
        if kinds == [.video] {
            return String(localized: "Please inspect the attached video.")
        }
        if attachments.count == 1 {
            return String(localized: "Please inspect the attached file.")
        }
        return String(localized: "Please inspect the attached files.")
    }
}

enum AgentRenameCommand {
    static func build(name: String) -> String {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmedName.isEmpty ? "/rename" : "/rename \(trimmedName)"
    }
}

enum AgentSlashCommandPrompt {
    static func inserting(commandName: String, into draft: String) -> String {
        let name = commandName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { $0 == "/" })
        guard !name.isEmpty else { return draft }
        let invocation = "/\(name)"
        let trimmedDraft = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedDraft.isEmpty { return invocation + " " }
        if trimmedDraft == invocation
            || trimmedDraft.hasPrefix(invocation + " ")
            || trimmedDraft.hasPrefix(invocation + "\n") {
            return draft
        }
        return invocation + " " + trimmedDraft
    }
}

enum AgentSkillPrompt {
    static func build(skillName: String?, text: String, imageDefaultText: String? = nil) -> String {
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let body = trimmedText.isEmpty ? (imageDefaultText ?? "") : trimmedText
        guard let skillName else { return body }

        let normalizedName = skillName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .drop(while: { $0 == "/" })
        guard !normalizedName.isEmpty else { return body }

        let invocation = "/\(normalizedName)"
        if body == invocation || body.hasPrefix(invocation + " ") || body.hasPrefix(invocation + "\n") {
            return body
        }
        return body.isEmpty ? invocation : "\(invocation) \(body)"
    }
}

struct RemoteDirectoryEntry: Codable, Sendable, Equatable, Identifiable {
    let name: String
    let path: String
    let hidden: Bool

    var id: String { path }
}

struct RemoteDirectoryListing: Codable, Sendable, Equatable {
    let path: String
    let parent_path: String?
    let entries: [RemoteDirectoryEntry]
}

struct RemoteAgentSession: Codable, Sendable, Equatable, Identifiable {
    let id: String
    let title: String
    let last_modified: String
    let is_running: Bool
}

func preferredAgentDirectory(in catalog: RemoteAgentCatalog) -> String {
    catalog.common_project_directories.first?.path ?? catalog.workspaces.first ?? ""
}

struct RemoteAgentDeviceSnapshot: Codable, Sendable {
    let device_id: String
    let revision: Int
    let agents: [RemoteAgent]
    let prompts: [RemoteAgentPrompt]
    let catalog: RemoteAgentCatalog?

    init(
        device_id: String,
        revision: Int,
        agents: [RemoteAgent],
        prompts: [RemoteAgentPrompt],
        catalog: RemoteAgentCatalog?
    ) {
        self.device_id = device_id
        self.revision = revision
        self.agents = agents
        self.prompts = prompts
        self.catalog = catalog
    }

    private enum CodingKeys: String, CodingKey {
        case device_id, revision, agents, prompts, catalog
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        device_id = try c.decodeIfPresent(String.self, forKey: .device_id) ?? ""
        revision = try c.decodeIfPresent(Int.self, forKey: .revision) ?? 0
        agents = try c.decodeIfPresent([RemoteAgent].self, forKey: .agents) ?? []
        prompts = try c.decodeIfPresent([RemoteAgentPrompt].self, forKey: .prompts) ?? []
        catalog = try c.decodeIfPresent(RemoteAgentCatalog.self, forKey: .catalog)
    }

    func withFallbackDeviceID(_ fallbackDeviceID: String) -> RemoteAgentDeviceSnapshot {
        guard device_id.isEmpty, !fallbackDeviceID.isEmpty else { return self }
        return RemoteAgentDeviceSnapshot(
            device_id: fallbackDeviceID,
            revision: revision,
            agents: agents,
            prompts: prompts,
            catalog: catalog
        )
    }
}

struct RemoteAgentActionResult: Codable, Sendable, Equatable {
    let accepted: Bool
    let delivery: String?
    let attachment_paths: [String]?

    init(accepted: Bool, delivery: String?, attachment_paths: [String]? = nil) {
        self.accepted = accepted
        self.delivery = delivery
        self.attachment_paths = attachment_paths
    }
}

struct RemoteAgentToolStep: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let name: String
    let category: String
    let title: String
    let subtitle: String?
    let input: String
    let output: String?
    let status: String
}

struct RemoteAgentCodeDiff: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let file_path: String
    let patch: String
    let additions: Int
    let deletions: Int

    var filename: String {
        let name = URL(fileURLWithPath: file_path).lastPathComponent
        return name.isEmpty ? file_path : name
    }

    var directoryDisplay: String {
        let dir = URL(fileURLWithPath: file_path).deletingLastPathComponent().path
        return dir == "/" || dir == "." ? "" : dir
    }

    var isDeleted: Bool {
        patch.contains("+++ /dev/null")
    }

    static func normalizedPathKey(for path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return path }
        return (trimmed as NSString).standardizingPath
    }

    /// Merges multiple edits to the same file into a single `RemoteAgentCodeDiff`
    /// while preserving first-seen file order, summing additions/deletions, and
    /// combining unified-diff hunks under one clean file header (aligned with
    /// Desktop's `AgentCodeDiff.mergedByFile(_:)`).
    static func merged(from diffs: [RemoteAgentCodeDiff]) -> [RemoteAgentCodeDiff] {
        guard diffs.count > 1 else { return diffs }

        var order: [String] = []
        var grouped: [String: [RemoteAgentCodeDiff]] = [:]
        order.reserveCapacity(diffs.count)

        for diff in diffs {
            let key = normalizedPathKey(for: diff.file_path)
            if grouped[key] == nil {
                order.append(key)
            }
            grouped[key, default: []].append(diff)
        }

        return order.compactMap { key -> RemoteAgentCodeDiff? in
            guard let items = grouped[key], let first = items.first else { return nil }
            guard items.count > 1 else { return first }

            let totalAdditions = items.reduce(0) { $0 + $1.additions }
            let totalDeletions = items.reduce(0) { $0 + $1.deletions }
            let mergedPatch = combinePatches(items, filePath: first.file_path)
            return RemoteAgentCodeDiff(
                id: "merged::\(first.id)",
                file_path: first.file_path,
                patch: mergedPatch,
                additions: totalAdditions,
                deletions: totalDeletions
            )
        }
    }

    private static func combinePatches(_ items: [RemoteAgentCodeDiff], filePath: String) -> String {
        let firstLines = items.first?.patch.components(separatedBy: "\n") ?? []
        let lastLines = items.last?.patch.components(separatedBy: "\n") ?? []
        let createdInFirst = firstLines.contains("--- /dev/null")
        let deletedInLast = lastLines.contains("+++ /dev/null")

        var output: [String] = ["diff --git a/\(filePath) b/\(filePath)"]
        if deletedInLast {
            output.append("--- a/\(filePath)")
            output.append("+++ /dev/null")
        } else if createdInFirst {
            output.append("--- /dev/null")
            output.append("+++ b/\(filePath)")
        } else {
            output.append("--- a/\(filePath)")
            output.append("+++ b/\(filePath)")
        }

        for item in items {
            var lines = item.patch.components(separatedBy: "\n")
            if lines.last == "" {
                lines.removeLast()
            }
            if let hunkStart = lines.firstIndex(where: { $0.hasPrefix("@@") }) {
                output.append(contentsOf: lines[hunkStart...])
            } else {
                let body = lines.filter { line in
                    !line.hasPrefix("diff --git ")
                        && !line.hasPrefix("index ")
                        && !line.hasPrefix("new file mode ")
                        && !line.hasPrefix("deleted file mode ")
                        && !line.hasPrefix("old mode ")
                        && !line.hasPrefix("new mode ")
                        && !line.hasPrefix("--- ")
                        && !line.hasPrefix("+++ ")
                }
                if !body.isEmpty {
                    output.append(contentsOf: body)
                }
            }
        }

        return output.joined(separator: "\n")
    }
}

/// Fast session-level lookup table mapping file paths (absolute, workspace-relative,
/// or unique filename) to their merged `RemoteAgentCodeDiff` so markdown file
/// references and changed-file cards stay aligned with Desktop's line diff stats.
struct RemoteAgentDiffLookup: Equatable, Sendable {
    static let empty = RemoteAgentDiffLookup(
        mergedDiffs: [],
        byStandardizedPath: [:],
        byRelativePath: [:],
        byUniqueFilename: [:],
        fingerprint: ""
    )

    let mergedDiffs: [RemoteAgentCodeDiff]
    let byStandardizedPath: [String: RemoteAgentCodeDiff]
    let byRelativePath: [String: RemoteAgentCodeDiff]
    let byUniqueFilename: [String: RemoteAgentCodeDiff]
    let fingerprint: String

    /// O(1) equality check via collision-resistant content fingerprint so SwiftUI
    /// row diffs never compare 4 copies of full merged unified-diff patches.
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.fingerprint == rhs.fingerprint
            && lhs.mergedDiffs.count == rhs.mergedDiffs.count
    }

    var isEmpty: Bool { mergedDiffs.isEmpty }

    static func build(
        turns: [RemoteAgentTurn],
        workingDirectory: String?
    ) -> RemoteAgentDiffLookup {
        let allDiffs = turns.flatMap(\.diffs)
        guard !allDiffs.isEmpty else { return .empty }
        let merged = RemoteAgentCodeDiff.merged(from: allDiffs)

        let normalizedWD: String? = {
            guard let wd = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !wd.isEmpty else { return nil }
            let std = (wd as NSString).standardizingPath
            return std.hasSuffix("/") ? std : std + "/"
        }()

        var byFull: [String: RemoteAgentCodeDiff] = [:]
        var byRel: [String: RemoteAgentCodeDiff] = [:]
        var filenameCounts: [String: Int] = [:]
        var filenameCandidate: [String: RemoteAgentCodeDiff] = [:]

        for diff in merged {
            let key = RemoteAgentCodeDiff.normalizedPathKey(for: diff.file_path)
            byFull[key] = diff

            if let normalizedWD {
                if key.hasPrefix(normalizedWD) {
                    let rel = String(key.dropFirst(normalizedWD.count))
                    if !rel.isEmpty {
                        byRel[rel] = diff
                    }
                } else if !key.hasPrefix("/") {
                    byRel[key] = diff
                    let joined = RemoteAgentCodeDiff.normalizedPathKey(for: normalizedWD + key)
                    byFull[joined] = diff
                }
            } else if !key.hasPrefix("/") {
                byRel[key] = diff
            }

            let name = diff.filename.lowercased()
            filenameCounts[name, default: 0] += 1
            filenameCandidate[name] = diff
        }

        var byUniqueName: [String: RemoteAgentCodeDiff] = [:]
        for (name, count) in filenameCounts where count == 1 {
            if let diff = filenameCandidate[name] {
                byUniqueName[name] = diff
            }
        }

        let fp = Self.computeFingerprint(merged: merged, normalizedWD: normalizedWD)
        return RemoteAgentDiffLookup(
            mergedDiffs: merged,
            byStandardizedPath: byFull,
            byRelativePath: byRel,
            byUniqueFilename: byUniqueName,
            fingerprint: fp
        )
    }

    private static func computeFingerprint(
        merged: [RemoteAgentCodeDiff],
        normalizedWD: String?
    ) -> String {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        let prime: UInt64 = 0x0000_0100_0000_01b3
        @inline(__always)
        func mix(_ str: String) {
            for byte in str.utf8 {
                h ^= UInt64(byte)
                h &*= prime
            }
            h ^= 0xFF
            h &*= prime
        }
        if let normalizedWD { mix(normalizedWD) }
        for diff in merged {
            mix(diff.id)
            mix(diff.file_path)
            h ^= UInt64(bitPattern: Int64(diff.additions)); h &*= prime
            h ^= UInt64(bitPattern: Int64(diff.deletions)); h &*= prime
            h ^= UInt64(diff.patch.utf8.count); h &*= prime
            mix(diff.patch)
        }
        return "\(merged.count):\(String(h, radix: 16))"
    }

    func match(path: String, workingDirectory: String?) -> RemoteAgentCodeDiff? {
        guard !isEmpty else { return nil }
        let key = RemoteAgentCodeDiff.normalizedPathKey(for: path)
        if let exact = byStandardizedPath[key] {
            return exact
        }
        if let rel = byRelativePath[key] {
            return rel
        }
        if let wd = workingDirectory?.trimmingCharacters(in: .whitespacesAndNewlines),
           !wd.isEmpty {
            let stdWD = (wd as NSString).standardizingPath
            let prefix = stdWD.hasSuffix("/") ? stdWD : stdWD + "/"
            if key.hasPrefix(prefix) {
                let rel = String(key.dropFirst(prefix.count))
                if let matched = byRelativePath[rel] {
                    return matched
                }
            } else if !key.hasPrefix("/") {
                let joined = RemoteAgentCodeDiff.normalizedPathKey(for: prefix + key)
                if let matched = byStandardizedPath[joined] {
                    return matched
                }
            }
        }
        let name = URL(fileURLWithPath: key).lastPathComponent.lowercased()
        if !name.isEmpty, let unique = byUniqueFilename[name] {
            return unique
        }
        return nil
    }
}

/// Mac-aligned monospace extension / symbol badge matching Desktop's
/// `WincConversationChangedFile.badge(for:isDark:)`.
struct RemoteFileTypeBadge: Equatable, Sendable {
    enum Content: Equatable, Sendable {
        case monogram(String)
        case symbol(String)
    }

    let content: Content
    let rgb: UInt32

    static func badge(for fileName: String, isDark: Bool) -> RemoteFileTypeBadge {
        let lower = fileName.lowercased()
        let pick: (UInt32, UInt32) -> UInt32 = { dark, light in isDark ? dark : light }

        if lower == "dockerfile" || lower.hasPrefix("dockerfile.") || lower.hasSuffix(".dockerfile") || lower == ".dockerignore" {
            return RemoteFileTypeBadge(content: .symbol("shippingbox"), rgb: pick(0x5AA9E6, 0x1D63B8))
        }
        if lower.hasPrefix(".git") || lower == ".mailmap" {
            return RemoteFileTypeBadge(content: .symbol("arrow.triangle.branch"), rgb: pick(0xF0806A, 0xC4442E))
        }
        if lower.hasSuffix(".lock") || lower == "package-lock.json" || lower == "go.sum" || lower == "package.resolved" {
            return RemoteFileTypeBadge(content: .symbol("lock"), rgb: pick(0x80858F, 0x8A8F99))
        }
        if lower == "package.json" || lower == "cargo.toml" || lower == "go.mod" || lower == "package.swift" || lower == "pyproject.toml" || lower == "podfile" {
            let color: UInt32 = switch lower {
            case "cargo.toml": pick(0xE79A6C, 0xB4551E)
            case "go.mod": pick(0x6CC4DC, 0x1C7F99)
            case "package.swift": pick(0xF0845E, 0xC4441E)
            case "pyproject.toml": pick(0x6CA6E0, 0x2F6FB0)
            default: pick(0xE57373, 0xC03A3A)
            }
            return RemoteFileTypeBadge(content: .symbol("shippingbox"), rgb: color)
        }
        if lower == "makefile" || lower == "justfile" || lower == "cmakelists.txt" || lower == "gradlew" {
            return RemoteFileTypeBadge(content: .symbol("terminal"), rgb: pick(0x8CCB84, 0x3D7F35))
        }

        let ext = (lower as NSString).pathExtension
        switch ext {
        case "swift":
            return RemoteFileTypeBadge(content: .monogram("SW"), rgb: pick(0xF0845E, 0xC4441E))
        case "kt", "kts":
            return RemoteFileTypeBadge(content: .monogram("KT"), rgb: pick(0xB38BE6, 0x7246B5))
        case "rs":
            return RemoteFileTypeBadge(content: .monogram("RS"), rgb: pick(0xE79A6C, 0xB4551E))
        case "py", "pyi", "ipynb":
            return RemoteFileTypeBadge(content: .monogram("PY"), rgb: pick(0x6CA6E0, 0x2F6FB0))
        case "js", "mjs", "cjs":
            return RemoteFileTypeBadge(content: .monogram("JS"), rgb: pick(0xE6C35C, 0x9A7A0E))
        case "jsx":
            return RemoteFileTypeBadge(content: .monogram("JS"), rgb: pick(0x61D0EC, 0x0E8AA8))
        case "ts", "mts", "cts":
            return RemoteFileTypeBadge(content: .monogram("TS"), rgb: pick(0x6C9FE0, 0x2D62B0))
        case "tsx":
            return RemoteFileTypeBadge(content: .monogram("TS"), rgb: pick(0x61D0EC, 0x0E8AA8))
        case "go":
            return RemoteFileTypeBadge(content: .monogram("GO"), rgb: pick(0x6CC4DC, 0x1C7F99))
        case "c", "h":
            return RemoteFileTypeBadge(content: .monogram("C"), rgb: pick(0x8FA6D6, 0x4A65A0))
        case "cpp", "cc", "hpp", "cxx", "mm", "m":
            return RemoteFileTypeBadge(content: .monogram("C++"), rgb: pick(0x8FA6D6, 0x4A65A0))
        case "cs":
            return RemoteFileTypeBadge(content: .monogram("C#"), rgb: pick(0x9B8BE0, 0x5A47B0))
        case "rb", "erb", "gemspec":
            return RemoteFileTypeBadge(content: .monogram("RB"), rgb: pick(0xE57373, 0xB23A3A))
        case "java":
            return RemoteFileTypeBadge(content: .monogram("JV"), rgb: pick(0xE08C5A, 0xA9521D))
        case "zig":
            return RemoteFileTypeBadge(content: .monogram("ZG"), rgb: pick(0xE0BD6A, 0x93700F))
        case "xml", "html", "htm", "xhtml", "plist", "xib", "storyboard", "vue", "svelte", "svg":
            return RemoteFileTypeBadge(content: .symbol("chevron.left.forwardslash.chevron.right"), rgb: pick(0xE68C66, 0xB04F24))
        case "css", "scss", "less", "sass":
            return RemoteFileTypeBadge(content: .symbol("chevron.left.forwardslash.chevron.right"), rgb: pick(0x72A8E0, 0x2F68A8))
        case "json", "jsonc", "xcstrings", "arb":
            return RemoteFileTypeBadge(content: .symbol("curlybraces"), rgb: pick(0xE0BD6A, 0x93700F))
        case "yml", "yaml", "toml", "ini", "conf", "cfg", "properties", "env":
            return RemoteFileTypeBadge(content: .symbol("slider.horizontal.3"), rgb: pick(0xD89A6A, 0x9A5A25))
        case "sh", "bash", "zsh", "fish":
            return RemoteFileTypeBadge(content: .symbol("terminal"), rgb: pick(0x8CCB84, 0x3D7F35))
        case "md", "markdown", "mdx":
            return RemoteFileTypeBadge(content: .monogram("MD"), rgb: pick(0x8FB3D9, 0x44709E))
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "icns", "ico", "tiff", "bmp":
            return RemoteFileTypeBadge(content: .symbol("photo"), rgb: pick(0x7CC38A, 0x2E8540))
        case "pdf", "doc", "docx", "epub", "rtf":
            return RemoteFileTypeBadge(content: .symbol("doc.text"), rgb: pick(0xE57373, 0xB23A3A))
        case "csv", "tsv", "xlsx", "xls":
            return RemoteFileTypeBadge(content: .symbol("tablecells"), rgb: pick(0x5CC6B8, 0x16806F))
        case "sql":
            return RemoteFileTypeBadge(content: .symbol("cylinder"), rgb: pick(0xE0BD6A, 0x93700F))
        case "gradle", "groovy", "scala", "proto":
            return RemoteFileTypeBadge(content: .symbol("chevron.left.forwardslash.chevron.right"), rgb: pick(0xB38BE6, 0x7246B5))
        case "txt", "log":
            return RemoteFileTypeBadge(content: .symbol("doc.text"), rgb: pick(0x8FB3D9, 0x44709E))
        default:
            return RemoteFileTypeBadge(content: .symbol("doc"), rgb: pick(0x9AA0AA, 0x6B707A))
        }
    }
}

struct RemoteAgentTimelineBlock: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let kind: String
    let text: String?
    let tools: [RemoteAgentToolStep]?
    let duration: Double?
    let is_running: Bool?

    init(
        id: String,
        kind: String,
        text: String? = nil,
        tools: [RemoteAgentToolStep]? = nil,
        duration: Double? = nil,
        is_running: Bool? = nil
    ) {
        self.id = id
        self.kind = kind
        self.text = text
        self.tools = tools
        self.duration = duration
        self.is_running = is_running
    }
}

struct RemoteAgentTurn: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let prompt: String?
    let responses: [String]
    let tools: [RemoteAgentToolStep]
    let diffs: [RemoteAgentCodeDiff]
    let duration: Double?
    let timeline: [RemoteAgentTimelineBlock]?
    let checklist: RemoteAgentSessionChecklist?

    init(
        id: String,
        prompt: String?,
        responses: [String],
        tools: [RemoteAgentToolStep],
        diffs: [RemoteAgentCodeDiff],
        duration: Double?,
        timeline: [RemoteAgentTimelineBlock]? = nil,
        checklist: RemoteAgentSessionChecklist? = nil
    ) {
        self.id = id
        self.prompt = prompt
        self.responses = responses
        self.tools = tools
        self.diffs = diffs
        self.duration = duration
        self.timeline = timeline
        self.checklist = checklist
    }
}

struct RemoteAgentTokenUsage: Codable, Equatable, Sendable {
    let input_tokens: UInt64
    let output_tokens: UInt64
    let total_tokens: UInt64
    let model: String?
    let cached_input_tokens: UInt64
    let cache_write_tokens: UInt64
    let reasoning_tokens: UInt64
    let last_turn_input_tokens: UInt64
    let last_turn_cached_input_tokens: UInt64
    let context_window: UInt64?
    let call_count: UInt64
    let reports_cache: Bool

    init(
        input_tokens: UInt64,
        output_tokens: UInt64,
        total_tokens: UInt64,
        model: String? = nil,
        cached_input_tokens: UInt64 = 0,
        cache_write_tokens: UInt64 = 0,
        reasoning_tokens: UInt64 = 0,
        last_turn_input_tokens: UInt64 = 0,
        last_turn_cached_input_tokens: UInt64 = 0,
        context_window: UInt64? = nil,
        call_count: UInt64 = 0,
        reports_cache: Bool = false
    ) {
        self.input_tokens = input_tokens
        self.output_tokens = output_tokens
        self.total_tokens = total_tokens
        self.model = model
        self.cached_input_tokens = cached_input_tokens
        self.cache_write_tokens = cache_write_tokens
        self.reasoning_tokens = reasoning_tokens
        self.last_turn_input_tokens = last_turn_input_tokens
        self.last_turn_cached_input_tokens = last_turn_cached_input_tokens
        self.context_window = context_window
        self.call_count = call_count
        self.reports_cache = reports_cache
    }

    enum CodingKeys: String, CodingKey {
        case input_tokens
        case output_tokens
        case total_tokens
        case model
        case cached_input_tokens
        case cache_write_tokens
        case reasoning_tokens
        case last_turn_input_tokens
        case last_turn_cached_input_tokens
        case context_window
        case call_count
        case reports_cache
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let input = try c.decodeIfPresent(UInt64.self, forKey: .input_tokens) ?? 0
        let output = try c.decodeIfPresent(UInt64.self, forKey: .output_tokens) ?? 0
        self.input_tokens = input
        self.output_tokens = output
        self.total_tokens = try c.decodeIfPresent(UInt64.self, forKey: .total_tokens) ?? (input + output)
        self.model = try c.decodeIfPresent(String.self, forKey: .model)
        self.cached_input_tokens = try c.decodeIfPresent(UInt64.self, forKey: .cached_input_tokens) ?? 0
        self.cache_write_tokens = try c.decodeIfPresent(UInt64.self, forKey: .cache_write_tokens) ?? 0
        self.reasoning_tokens = try c.decodeIfPresent(UInt64.self, forKey: .reasoning_tokens) ?? 0
        self.last_turn_input_tokens = try c.decodeIfPresent(UInt64.self, forKey: .last_turn_input_tokens) ?? 0
        self.last_turn_cached_input_tokens = try c.decodeIfPresent(UInt64.self, forKey: .last_turn_cached_input_tokens) ?? 0
        self.context_window = try c.decodeIfPresent(UInt64.self, forKey: .context_window)
        self.call_count = try c.decodeIfPresent(UInt64.self, forKey: .call_count) ?? 0
        self.reports_cache = try c.decodeIfPresent(Bool.self, forKey: .reports_cache)
            ?? (self.cached_input_tokens > 0 || self.last_turn_cached_input_tokens > 0)
    }

    var hasData: Bool {
        total_tokens > 0 || input_tokens > 0 || output_tokens > 0 || last_turn_input_tokens > 0
    }

    /// Latest single-step prompt size representing live context-window occupancy.
    /// Never falls back to cumulative multi-turn `input_tokens`, which grows across
    /// tool-calling steps and can exceed the model's context window by orders of magnitude.
    var effectiveContextTokens: UInt64 {
        last_turn_input_tokens
    }

    var hasContextOccupancy: Bool {
        last_turn_input_tokens > 0
    }

    var isLiveSingleTurnContext: Bool {
        last_turn_input_tokens > 0
    }

    var effectiveCacheHitTokens: UInt64 {
        if last_turn_input_tokens > 0 && last_turn_cached_input_tokens > 0 {
            return last_turn_cached_input_tokens
        }
        return cached_input_tokens
    }

    var cacheHitPercent: Int? {
        guard reports_cache || cached_input_tokens > 0 || last_turn_cached_input_tokens > 0 else {
            return nil
        }
        let useLastTurn = last_turn_input_tokens > 0 && last_turn_cached_input_tokens > 0
        let denom = useLastTurn ? last_turn_input_tokens : input_tokens
        let numer = useLastTurn ? last_turn_cached_input_tokens : cached_input_tokens
        guard denom > 0 else { return nil }
        return min(100, Int((Double(numer) / Double(denom) * 100.0).rounded()))
    }

    func resolvedContextWindowLimit(fallbackModel: String? = nil) -> UInt64? {
        if let context_window, context_window > 0 {
            return context_window
        }
        return TokenCountFormatter.contextWindowLimit(for: model ?? fallbackModel)
    }

    func contextUsageFraction(fallbackModel: String? = nil) -> Double? {
        guard hasContextOccupancy,
              let limit = resolvedContextWindowLimit(fallbackModel: fallbackModel),
              limit > 0 else {
            return nil
        }
        return min(1.0, max(0.0, Double(effectiveContextTokens) / Double(limit)))
    }

    func contextUsagePercent(fallbackModel: String? = nil) -> Int? {
        guard let fraction = contextUsageFraction(fallbackModel: fallbackModel) else {
            return nil
        }
        return min(100, max(0, Int((fraction * 100.0).rounded())))
    }
}

struct RemoteAgentChecklistStep: Codable, Equatable, Hashable, Sendable {
    let id: String?
    let title: String
    let active_form: String?
    let status: String
    let priority: String?

    var stableID: String {
        if let id, !id.isEmpty { return "step-\(id)" }
        return "step-\(title)-\(status)"
    }
}

struct RemoteAgentSessionChecklist: Codable, Equatable, Hashable, Sendable {
    let steps: [RemoteAgentChecklistStep]
    let explanation: String?
    let source_tool: String?
    let turn_id: String?
    let updated_at_secs: Double?

    var totalCount: Int { steps.count }
    var completedCount: Int { steps.filter { $0.status == "completed" }.count }
    var inProgressSteps: [RemoteAgentChecklistStep] { steps.filter { $0.status == "in_progress" } }
    var hasIncompleteSteps: Bool { steps.contains { $0.status == "in_progress" || $0.status == "pending" } }
    var hasFailedSteps: Bool { steps.contains { $0.status == "failed" } }
    var allFinished: Bool { !steps.isEmpty && !hasIncompleteSteps && !hasFailedSteps }
    var progressFraction: Double {
        guard totalCount > 0 else { return 0 }
        return Double(completedCount) / Double(totalCount)
    }

    func isVisibleForThread(latestTurnID: String?) -> Bool {
        guard !steps.isEmpty else { return false }
        if hasIncompleteSteps || hasFailedSteps { return true }
        guard let turn_id, !turn_id.isEmpty, let latestTurnID, !latestTurnID.isEmpty else {
            return true
        }
        return turn_id == latestTurnID
    }

    var headerSummary: String? {
        if let first = inProgressSteps.first {
            let text = (first.active_form?.isEmpty == false ? first.active_form! : first.title)
            return inProgressSteps.count > 1 ? "\(text) (+\(inProgressSteps.count - 1))" : text
        }
        if let explanation, !explanation.isEmpty { return explanation }
        if allFinished { return String(localized: "All steps completed") }
        return steps.first(where: { $0.status == "failed" })?.title
            ?? steps.first(where: { $0.status == "pending" })?.title
    }
}

struct RemoteAgentPendingQuestionOption: Codable, Equatable, Sendable, Hashable {
    let label: String
    let description: String?
}

struct RemoteAgentPendingQuestionItem: Codable, Equatable, Sendable, Hashable {
    let header: String?
    let question: String
    let options: [RemoteAgentPendingQuestionOption]
    let is_multi_select: Bool

    init(
        header: String? = nil,
        question: String,
        options: [RemoteAgentPendingQuestionOption],
        is_multi_select: Bool = false
    ) {
        self.header = header
        self.question = question
        self.options = options
        self.is_multi_select = is_multi_select
    }

    init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        header = try c.decodeIfPresent(String.self, forKey: .header)
        question = try c.decode(String.self, forKey: .question)
        options = try c.decodeIfPresent([RemoteAgentPendingQuestionOption].self, forKey: .options) ?? []
        is_multi_select = try c.decodeIfPresent(Bool.self, forKey: .is_multi_select) ?? false
    }
}

struct RemoteAgentPendingQuestion: Codable, Equatable, Sendable, Identifiable {
    let tool_id: String
    let tool_name: String
    let turn_id: String?
    let items: [RemoteAgentPendingQuestionItem]

    var id: String { tool_id }
}

struct RemoteTerminalQuestionAnswerPayload: Equatable, Sendable {
    let optionIndices: [Int]
    let selectedLabels: [String]
    let customText: String?
    let isMultiSelect: Bool
    let optionCount: Int

    init(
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

    var dictionary: [String: Any] {
        var dict: [String: Any] = [
            "option_indices": optionIndices,
            "is_multi_select": isMultiSelect,
            "option_count": optionCount,
        ]
        if !selectedLabels.isEmpty {
            dict["selected_labels"] = selectedLabels
        }
        if let customText, !customText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            dict["custom_text"] = customText.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return dict
    }
}

struct RemoteAgentExecutionDetail: Codable, Equatable, Sendable {
    let session_id: String
    let working_directory: String?
    let total_turns: Int
    let start_turn_index: Int?
    let has_more: Bool?
    let turns: [RemoteAgentTurn]
    let token_usage: RemoteAgentTokenUsage?
    let checklist: RemoteAgentSessionChecklist?
    let pending_question: RemoteAgentPendingQuestion?
    let snapshot_revision: Int?
    let content_signature: Int?

    init(
        session_id: String,
        working_directory: String?,
        total_turns: Int,
        turns: [RemoteAgentTurn],
        token_usage: RemoteAgentTokenUsage?,
        checklist: RemoteAgentSessionChecklist? = nil,
        pending_question: RemoteAgentPendingQuestion? = nil,
        snapshot_revision: Int? = nil,
        content_signature: Int? = nil,
        start_turn_index: Int? = nil,
        has_more: Bool? = nil
    ) {
        self.session_id = session_id
        self.working_directory = working_directory
        self.total_turns = total_turns
        self.start_turn_index = start_turn_index
        self.has_more = has_more
        self.turns = turns
        self.token_usage = token_usage
        self.checklist = checklist
        self.pending_question = pending_question
        self.snapshot_revision = snapshot_revision
        self.content_signature = content_signature
    }
}

/// Conditional `agents.detail` fetch outcome supporting backward-compatible
/// `known_content_signature` validation (`unchanged: true`) without re-transferring
/// multi-hundred-KB transcripts over cellular links.
enum RemoteAgentDetailFetchResult: Decodable, Equatable, Sendable {
    case unchanged(sessionID: String, contentSignature: Int?, snapshotRevision: Int?, totalTurns: Int?)
    case detail(RemoteAgentExecutionDetail)

    private enum ProbeKeys: String, CodingKey {
        case unchanged
        case session_id
        case content_signature
        case snapshot_revision
        case total_turns
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: ProbeKeys.self)
        if try container.decodeIfPresent(Bool.self, forKey: .unchanged) == true {
            self = .unchanged(
                sessionID: try container.decodeIfPresent(String.self, forKey: .session_id) ?? "",
                contentSignature: try container.decodeIfPresent(Int.self, forKey: .content_signature),
                snapshotRevision: try container.decodeIfPresent(Int.self, forKey: .snapshot_revision),
                totalTurns: try container.decodeIfPresent(Int.self, forKey: .total_turns)
            )
            return
        }
        self = .detail(try RemoteAgentExecutionDetail(from: decoder))
    }
}

/// Persisted per-user record of a previously seen or opened Agent session so
/// users can browse, search, and read past sessions offline or after they end.
struct SavedAgentSessionRecord: Identifiable, Equatable, Sendable {
    var id: String { "\(deviceID)::\(sessionID)" }
    let deviceID: String
    let sessionID: String
    let deviceName: String
    let agent: RemoteAgent
    let lastSeenLiveAt: Date
    let hasCachedDetail: Bool
}

/// Lightweight metadata entry for a historical CLI Agent session synced from
/// `AdeckDaemon`'s `agents.history` RPC (contains zero turns/messages/diffs;
/// detailed conversation content is fetched lazily via `agents.detail` on tap).
struct RemoteHistorySessionSummary: Codable, Identifiable, Equatable, Sendable {
    let session_id: String
    let source: String
    let display_name: String
    let title: String
    let cwd: String
    let last_modified_secs: Int64
    let transcript_path: String?
    let supports_resume: Bool

    var id: String { "\(source)::\(session_id)" }

    var lastModifiedDate: Date {
        Date(timeIntervalSince1970: TimeInterval(last_modified_secs))
    }

    /// Returns `true` when this historical index record belongs to an AdeckDaemon
    /// Bot execution (managed `bot` / `runtime-homes` / `worktrees` path or
    /// AdeckDaemon Coordinator prompt) so it is excluded from Agent History Sessions.
    var isBotExecutionRecord: Bool {
        RemoteAgent.isBotManagedPath(cwd)
            || RemoteAgent.isBotManagedPath(transcript_path)
            || RemoteAgent.isBotCoordinatorPromptTitle(title)
    }

    func toRemoteAgent(deviceID: String) -> RemoteAgent {
        let iso = last_modified_secs > 0
            ? RemoteAgent.fastISO8601String(unixSeconds: last_modified_secs)
            : ""
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTitle = trimmedTitle.isEmpty ? session_id : trimmedTitle
        return RemoteAgent(
            id: "\(deviceID)::history::\(source)::\(session_id)",
            session_id: session_id,
            device_id: deviceID,
            source: source,
            display_name: display_name,
            title: effectiveTitle,
            cwd: cwd.isEmpty ? nil : cwd,
            status: .idle,
            terminal_id: nil,
            foreground_pid: 0,
            agent_pid: 0,
            current_tool: nil,
            tool_description: nil,
            last_user_prompt: nil,
            last_assistant_message: nil,
            messages: nil,
            last_activity: iso,
            prompt_submitted_at: iso,
            interrupted: false,
            is_remote: false,
            remote_host_id: nil,
            remote_host_name: nil,
            model: nil,
            reasoning_effort: nil,
            permission_mode: nil,
            provider_id: nil,
            provider_name: nil,
            origin: nil,
            hook_session_id: nil,
            provider_session_id: session_id,
            transcript_path: transcript_path,
            pending_launch: nil
        )
    }
}

struct RemoteHistoryIndexResponse: Decodable, Equatable, Sendable {
    let unchanged: Bool
    let signature: Int64
    let total: Int
    let truncated: Bool
    let items: [RemoteHistorySessionSummary]?
}

// MARK: - Bot Execution History Exclusion Helpers

extension RemoteAgent {
    /// Returns `true` when `rawPath` points inside AdeckDaemon's internal managed
    /// Bot directories (`~/.adeck/daemon/bot`, `~/.adeck/daemon-debug/bot`,
    /// `runtime-homes`, or `worktrees`), matching strict path components so user
    /// repos containing "bot" in their name are never excluded.
    static func isBotManagedPath(_ rawPath: String?) -> Bool {
        guard var trimmed = rawPath?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return false
        }
        if let hashIdx = trimmed.firstIndex(of: "#") {
            trimmed = String(trimmed[..<hashIdx])
        }
        let components = trimmed
            .split(separator: "/")
            .map { $0.lowercased() }
        guard components.count >= 3 else { return false }
        for idx in 0...(components.count - 3) {
            if components[idx] == ".adeck" {
                let profile = components[idx + 1]
                let leaf = components[idx + 2]
                if (profile == "daemon" || profile == "daemon-debug"),
                   (leaf == "bot" || leaf == "runtime-homes" || leaf == "worktrees") {
                    return true
                }
                if profile == "adeck-daemon" && leaf == "runtime-homes" {
                    return true
                }
            }
        }
        return false
    }

    /// Returns `true` when `rawTitle` begins with AdeckDaemon's Coordinator system
    /// prompt prefix (`"You are AdeckDaemon Coordinator"`).
    static func isBotCoordinatorPromptTitle(_ rawTitle: String?) -> Bool {
        guard let trimmed = rawTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return false
        }
        return trimmed.lowercased().hasPrefix("you are adeckdaemon coordinator")
    }

    /// Returns `true` when this agent record represents a Bot execution rather
    /// than an interactive CLI Agent thread.
    var isBotExecutionRecord: Bool {
        if let origin = origin?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           ["adeck_daemon", "bot", "bot_delegation", "cron"].contains(origin) {
            return true
        }
        return Self.isBotManagedPath(cwd)
            || Self.isBotManagedPath(transcript_path)
            || Self.isBotCoordinatorPromptTitle(title)
            || Self.isBotCoordinatorPromptTitle(last_user_prompt)
    }
}

extension RemoteAgentSession {
    func isBotExecutionRecord(cwd: String?) -> Bool {
        RemoteAgent.isBotManagedPath(cwd)
            || RemoteAgent.isBotCoordinatorPromptTitle(title)
    }
}

struct CachedHistoryIndexRecord: Codable, Equatable, Sendable {
    let signature: Int64
    let total: Int
    let truncated: Bool
    let items: [RemoteHistorySessionSummary]
    let syncedAt: Date
}
