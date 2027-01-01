import AdeckCore
import Darwin
import Foundation

/// Something an agent reported while one headless turn was running.
enum ALAgentTurnEvent: Sendable {
    /// The agent's own session/thread id, kept so a follow-up can resume it.
    case sessionID(String)
    /// The assistant transcript so far, in full. Agents re-send whole messages
    /// rather than deltas, so carrying the full text keeps the UI correct even
    /// when a message is repeated.
    case transcript(String)
    /// The tools Claude confirmed were available when the turn initialized.
    case availableTools(Set<String>)
    /// A failure the agent reported inside its own output stream.
    case failed(String)
    case finished(exitCode: Int32, stderr: String)
}

/// Turns an agent's stdout into a transcript by delegating NDJSON protocol
/// decoding to the shared Rust `adeck-agent-core` `StreamDecoder`.
struct ALAgentTranscriptParser {
    let shape: ALAgent.Transcript

    private final class DecoderBox {
        let bridge: AdeckDaemonStreamDecoderClient
        init(agentID: String) {
            self.bridge = AdeckDaemonStreamDecoderClient(agentID: agentID)
        }
    }

    private var decoderBox: DecoderBox?
    private var accumulated = ""
    private var lastSessionID: String?
    private var lastModel: String?
    private(set) var recordedTurns: [RecordedTokenTurn] = []
    private let sourceID: String?
    private let cwd: String?

    init(
        shape: ALAgent.Transcript,
        sourceID: String? = nil,
        cwd: String? = nil,
        fallbackModel: String? = nil
    ) {
        self.shape = shape
        self.sourceID = sourceID
        self.cwd = cwd
        self.lastModel = fallbackModel
    }

    var transcript: String {
        accumulated
    }

    private var decoderAgentID: String {
        if let sourceID {
            let canonical = AdeckDaemonAgentClient.canonicalDesktopIDSync(sourceID)
            if !canonical.isEmpty { return canonical }
        }
        switch shape {
        case .claudeStreamJSON: return "claude"
        case .codexJSONL: return "codex"
        case .openCodeJSONL: return "opencode"
        case .agyStreamJSON: return "agy"
        case .plainText: return "plain_text"
        }
    }

    /// Feeds one line of JSON output, or one raw chunk for plain-text agents.
    mutating func consume(_ text: String) -> [ALAgentTurnEvent] {
        if shape == .plainText {
            guard !text.isEmpty else { return [] }
            accumulated += text
            return [.transcript(accumulated)]
        }

        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty, line.hasPrefix("{") else { return [] }

        let box = decoderBox ?? {
            let created = DecoderBox(agentID: decoderAgentID)
            decoderBox = created
            return created
        }()

        let rawEvents = box.bridge.pushLineEvents(line)
        var events: [ALAgentTurnEvent] = []
        var appendedDelta = false

        for ev in rawEvents {
            switch ev {
            case .sessionId(let session):
                if session != lastSessionID {
                    lastSessionID = session
                    events.append(.sessionID(session))
                }
            case .delta(let delta):
                if !delta.isEmpty {
                    accumulated += delta
                    appendedDelta = true
                }
            case .availableTools(let tools):
                events.append(.availableTools(Set(tools)))
            case .error(let message):
                let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
                events.append(.failed(trimmed.isEmpty ? String(localized: "The agent reported an error.") : trimmed))
            case .usage(let rawUsage):
                if let m = rawUsage.model, !m.isEmpty {
                    lastModel = m
                }
                if let sourceID,
                   AdeckDaemonAgentClient.canonicalDesktopIDSync(sourceID) == "cursor",
                   rawUsage.inputTokens > 0 || rawUsage.outputTokens > 0 {
                    let sessionID = lastSessionID ?? UUID().uuidString
                    let turn = RecordedTokenTurn(
                        id: "cursor:\(sessionID):\(UUID().uuidString)",
                        sourceID: "cursor",
                        sessionID: sessionID,
                        model: rawUsage.model ?? lastModel,
                        timestamp: Date(),
                        cwd: cwd,
                        inputTokens: rawUsage.inputTokens,
                        outputTokens: rawUsage.outputTokens,
                        cacheReadTokens: rawUsage.cachedInputTokens,
                        cacheWriteTokens: rawUsage.cacheWriteTokens,
                        reasoningTokens: rawUsage.reasoningTokens,
                        reportsCache: rawUsage.reportsCache
                    )
                    recordedTurns.append(turn)
                }
            case .thinking, .activity, .status, .other:
                break
            }
        }

        if appendedDelta {
            events.append(.transcript(accumulated))
        }
        return events
    }
}

/// Runs one headless agent turn as a child process, streaming its transcript.
struct ALAgentProcess: Sendable {
    /// Handle returned via `onProcessTerminationHandle` to terminate a running
    /// headless process and its entire descendant tree synchronously or with
    /// asynchronous SIGKILL escalation.
    struct TerminationHandle: Sendable {
        private let handler: @Sendable (Bool) -> Void

        init(_ handler: @escaping @Sendable (Bool) -> Void) {
            self.handler = handler
        }

        func terminate(synchronousEscalation: Bool = false) {
            handler(synchronousEscalation)
        }
    }

    let agent: ALAgent
    let binary: String
    let prompt: String
    let model: String?
    let resumeSessionID: String?
    let cwd: String
    var claudePermissionMode: ALClaudePermissionMode = .standard
    var bridgeMode = false
    /// Extra provider-specific arguments inserted immediately before the prompt.
    /// AdeckDaemon uses this to configure its constrained CLI tool surface
    /// without widening the generic Ask AI permission recipe.
    var additionalArgumentsBeforePrompt: [String] = []
    var environmentOverrides: [String: String] = [:]
    /// Directories prepended to `PATH` for injected helper CLIs (e.g. `adeck-daemon`).
    var prependedPathDirectories: [String] = []
    /// Optional wall-clock execution timeout (seconds) to prevent hung headless children.
    var timeoutSeconds: TimeInterval? = 900
    /// Grace window between `SIGTERM` and `SIGKILL` escalation when cancelling.
    var terminationGraceSeconds: TimeInterval = 1.5
    /// Optional synchronous termination callback registered as soon as the child
    /// `Process` is constructed so shutdown and cancel paths can stop it and its
    /// entire descendant process tree without awaiting an actor.
    var onProcessTerminationHandle: (@Sendable (TerminationHandle) -> Void)?
    /// Optional lifecycle callback invoked with `(pid, true)` once the child process
    /// starts and `(pid, false)` when it finishes, used for resource attribution.
    var onProcessLifecycle: (@Sendable (pid_t, Bool) -> Void)?

    func commandArguments() -> [String] {
        let baseArguments = agent.arguments(
            prompt: prompt,
            model: model,
            resumeSessionID: resumeSessionID,
            claudePermissionMode: claudePermissionMode
        )
        var inserted: [String] = []
        if bridgeMode { inserted += bridgeArguments(for: agent) }
        inserted += additionalArgumentsBeforePrompt
        if (agent.kind == .gemini || agent.kind == .agy), baseArguments.count >= 2,
           baseArguments[baseArguments.count - 2] == "-p" {
            let prefix = Array(baseArguments.dropLast(2)) + inserted
            let promptValue = baseArguments[baseArguments.count - 1]
            if agent.kind == .agy && promptValue.hasPrefix("-") {
                return prefix + ["-p=\(promptValue)"]
            }
            return prefix + ["-p", promptValue]
        }
        guard let promptArgument = baseArguments.last else { return baseArguments }
        let needsPromptSeparator = !additionalArgumentsBeforePrompt.isEmpty || promptArgument.hasPrefix("-")
        guard !inserted.isEmpty || needsPromptSeparator else { return baseArguments }
        let promptSeparator = needsPromptSeparator ? ["--"] : []
        return Array(baseArguments.dropLast()) + inserted + promptSeparator + [promptArgument]
    }

    /// Events in the order the agent produced them. Cancelling the consuming
    /// task terminates the child process.
    func events() -> AsyncThrowingStream<ALAgentTurnEvent, Error> {
        let agent = agent
        let arguments = commandArguments()
        let binary = binary
        let cwd = cwd
        let environmentOverrides = environmentOverrides
        let prependedPathDirectories = prependedPathDirectories
        let timeoutSeconds = timeoutSeconds
        let terminationGraceSeconds = terminationGraceSeconds
        let onProcessTerminationHandle = onProcessTerminationHandle
        let onProcessLifecycle = onProcessLifecycle

        return AsyncThrowingStream { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: binary)
            process.arguments = arguments
            process.currentDirectoryURL = URL(fileURLWithPath: cwd)
            var environment = ALAgentCatalog.childEnvironment()
            environmentOverrides.forEach { environment[$0.key] = $0.value }
            let extraPaths = prependedPathDirectories.filter { !$0.isEmpty }
            if !extraPaths.isEmpty {
                let existingPath = environment["PATH"] ?? ""
                let combined = existingPath.isEmpty
                    ? extraPaths.joined(separator: ":")
                    : (extraPaths + [existingPath]).joined(separator: ":")
                environment["PATH"] = combined
            }
            process.environment = environment

            let output = Pipe()
            let errors = Pipe()
            process.standardOutput = output
            process.standardError = errors
            // Several of these CLIs append piped stdin to the prompt, and Codex
            // blocks waiting for it, so there must be nothing to read.
            process.standardInput = FileHandle.nullDevice

            let box = ProcessBox(process, graceSeconds: terminationGraceSeconds)
            onProcessTerminationHandle?(TerminationHandle { synchronousEscalation in
                box.terminate(synchronousEscalation: synchronousEscalation)
            })
            continuation.onTermination = { _ in box.terminate() }

            let stderrTail = StderrTail()
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    guard try box.start() else {
                        continuation.finish()
                        return
                    }
                } catch {
                    continuation.finish(throwing: error)
                    return
                }
                let childPID = process.processIdentifier
                if childPID > 0 {
                    onProcessLifecycle?(childPID, true)
                }
                defer {
                    if childPID > 0 {
                        onProcessLifecycle?(childPID, false)
                    }
                }

                let timeoutTimer: DispatchSourceTimer?
                if let timeoutSeconds, timeoutSeconds > 0 {
                    let timer = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                    timer.schedule(deadline: .now() + timeoutSeconds)
                    timer.setEventHandler {
                        box.terminate()
                    }
                    timer.resume()
                    timeoutTimer = timer
                } else {
                    timeoutTimer = nil
                }
                defer { timeoutTimer?.cancel() }

                DispatchQueue.global(qos: .utility).async {
                    // Drained independently: a full stderr pipe would stall the agent.
                    while true {
                        let chunk = errors.fileHandleForReading.availableData
                        if chunk.isEmpty { break }
                        stderrTail.append(chunk)
                    }
                }

                var parser = ALAgentTranscriptParser(
                    shape: agent.transcript,
                    sourceID: agent.kind == .cursor ? "cursor" : nil,
                    cwd: cwd,
                    fallbackModel: model
                )
                var recordedCount = 0
                var pending = Data()
                let handle = output.fileHandleForReading

                let flushRecordedTurns = {
                    while recordedCount < parser.recordedTurns.count {
                        AgentTokenLedger.shared.record(parser.recordedTurns[recordedCount])
                        recordedCount += 1
                    }
                }

                while true {
                    let chunk = handle.availableData
                    if chunk.isEmpty { break }

                    if agent.transcript == .plainText {
                        let text = String(data: chunk, encoding: .utf8) ?? ""
                        for event in parser.consume(text) { continuation.yield(event) }
                        flushRecordedTurns()
                        continue
                    }

                    pending.append(chunk)
                    while let newline = pending.firstIndex(of: UInt8(ascii: "\n")) {
                        let line = String(data: pending[pending.startIndex..<newline], encoding: .utf8) ?? ""
                        pending.removeSubrange(pending.startIndex...newline)
                        for event in parser.consume(line) { continuation.yield(event) }
                        flushRecordedTurns()
                    }
                }

                if !pending.isEmpty {
                    let line = String(data: pending, encoding: .utf8) ?? ""
                    for event in parser.consume(line) { continuation.yield(event) }
                    flushRecordedTurns()
                }

                process.waitUntilExit()
                box.markExited()
                continuation.yield(
                    .finished(exitCode: process.terminationStatus, stderr: stderrTail.text))
                continuation.finish()
            }
        }
    }

    private func bridgeArguments(for agent: ALAgent) -> [String] {
        guard bridgeMode else { return [] }
        switch agent.kind {
        case .claude:
            return [
                "--permission-mode", "manual",
                "--permission-prompts", "none",
                "--tools", "",
            ]
        case .cursor:
            return ["--sandbox", "enabled"]
        case .agy:
            return ["--mode", "plan"]
        case .codex, .traeCli:
            return []
        case .openCode, .gemini:
            return [] // Excluded from the bridge picker until a read-only mode is verified.
        }
    }

    /// `Process` isn't `Sendable`, and the cancellation handler runs on whatever
    /// thread drops the stream, so termination goes through a lock.
    private final class ProcessBox: @unchecked Sendable {
        private let lock = NSLock()
        private let process: Process
        private let graceSeconds: TimeInterval
        private var canceled = false
        private var exited = false
        private var startedPID: pid_t = 0
        private var rootStartTime: TimeInterval?
        private var capturedTargets: [pid_t: TimeInterval?] = [:]
        private var capturedPGIDs: Set<pid_t> = []
        private var escalationScheduled = false

        init(_ process: Process, graceSeconds: TimeInterval = 1.5) {
            self.process = process
            self.graceSeconds = max(0.05, graceSeconds)
        }

        /// Atomically checks cancellation and starts the process. Holding the
        /// lock across `run()` closes the race where cancellation arrived just
        /// before Foundation spawned the child.
        func start() throws -> Bool {
            lock.lock()
            defer { lock.unlock() }
            guard !canceled else { return false }
            try process.run()
            let pid = process.processIdentifier
            if pid > 0 {
                startedPID = pid
                // Isolate the child into its own process group so termination reaches
                // background subshells and grandchildren even if they outlive the root.
                _ = setpgid(pid, pid)
                let table = ProcessTreeSampler.readProcessTable()
                rootStartTime = table.startTimeByPID[pid]
            }
            return true
        }

        func markExited() {
            lock.lock()
            exited = true
            lock.unlock()
        }

        func terminate(synchronousEscalation: Bool = false) {
            let hostPID = getpid()
            let hostPGID = getpgrp()

            let (pid, targets, pgids, shouldScheduleAsync, shouldTerminateProcess, rootStart): (
                pid_t,
                [pid_t: TimeInterval?],
                Set<pid_t>,
                Bool,
                Bool,
                TimeInterval?
            ) = lock.withLock {
                canceled = true
                let currentPID = startedPID
                guard currentPID > 0 else {
                    return (0, [:], [], false, false, nil)
                }
                let table = ProcessTreeSampler.readProcessTable()
                let discovered = Self.collectSubtreeTargets(
                    rootPID: currentPID,
                    expectedRootStartTime: rootStartTime,
                    table: table,
                    hostPID: hostPID,
                    hostPGID: hostPGID
                )
                for (targetPID, startTime) in discovered.targets {
                    if capturedTargets[targetPID] == nil {
                        capturedTargets[targetPID] = startTime
                    }
                }
                capturedPGIDs.formUnion(discovered.pgids)

                // If the process already exited cleanly and no descendants remain, do nothing.
                if exited && capturedTargets.isEmpty && capturedPGIDs.isEmpty {
                    return (0, [:], [], false, false, nil)
                }

                let scheduleAsync = !synchronousEscalation && !escalationScheduled
                if scheduleAsync {
                    escalationScheduled = true
                }
                return (
                    currentPID,
                    capturedTargets,
                    capturedPGIDs,
                    scheduleAsync,
                    process.isRunning,
                    rootStartTime
                )
            }

            guard pid > 0 else { return }

            Self.signalTargets(targets: targets, pgids: pgids, signal: SIGTERM, hostPID: hostPID, hostPGID: hostPGID)
            if shouldTerminateProcess {
                process.terminate()
            }

            if synchronousEscalation {
                let deadline = Date().addingTimeInterval(min(graceSeconds, 0.25))
                while Date() < deadline {
                    let survivors = Self.survivingTargets(
                        rootPID: pid,
                        expectedRootStartTime: rootStart,
                        capturedTargets: targets,
                        capturedPGIDs: pgids,
                        hostPID: hostPID,
                        hostPGID: hostPGID
                    )
                    if survivors.targets.isEmpty && survivors.pgids.isEmpty {
                        return
                    }
                    usleep(25_000)
                }
                let survivors = Self.survivingTargets(
                    rootPID: pid,
                    expectedRootStartTime: rootStart,
                    capturedTargets: targets,
                    capturedPGIDs: pgids,
                    hostPID: hostPID,
                    hostPGID: hostPGID
                )
                Self.signalTargets(
                    targets: survivors.targets,
                    pgids: survivors.pgids,
                    signal: SIGKILL,
                    hostPID: hostPID,
                    hostPGID: hostPGID
                )
            } else if shouldScheduleAsync {
                let delay = graceSeconds
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delay) {
                    let survivors = Self.survivingTargets(
                        rootPID: pid,
                        expectedRootStartTime: rootStart,
                        capturedTargets: targets,
                        capturedPGIDs: pgids,
                        hostPID: hostPID,
                        hostPGID: hostPGID
                    )
                    Self.signalTargets(
                        targets: survivors.targets,
                        pgids: survivors.pgids,
                        signal: SIGKILL,
                        hostPID: hostPID,
                        hostPGID: hostPGID
                    )
                }
            }
        }

        private static func collectSubtreeTargets(
            rootPID: pid_t,
            expectedRootStartTime: TimeInterval?,
            table: ProcessTreeSampler.ProcessTable,
            hostPID: pid_t,
            hostPGID: pid_t
        ) -> (targets: [pid_t: TimeInterval?], pgids: Set<pid_t>) {
            guard rootPID > 0, rootPID != hostPID else {
                return ([:], [])
            }
            let hostExecutablePath = ProcessTreeSampler.resolveExecutablePath(pid: hostPID)
            func isForeign(_ pid: pid_t) -> Bool {
                ProcessTreeSampler.isForeignAdeckHost(
                    pid: pid,
                    hostPID: hostPID,
                    hostExecutablePath: hostExecutablePath,
                    executablePathProvider: ProcessTreeSampler.resolveExecutablePath
                )
            }

            var queue: [pid_t] = []
            if table.parentByPID[rootPID] != nil {
                let rootMatchesStart: Bool = {
                    guard let expected = expectedRootStartTime,
                          let actual = table.startTimeByPID[rootPID] else {
                        return true
                    }
                    return abs(actual - expected) <= 2.0
                }()
                if rootMatchesStart {
                    queue.append(rootPID)
                }
            }

            // Include members of the child's dedicated process group (if isolated from Adeck's)
            // so grandchildren reparented to PID 1 within the group are still captured.
            if rootPID != hostPGID, let groupMembers = table.pidsByPGID[rootPID] {
                for member in groupMembers where member > 0 && member != hostPID && !isForeign(member) {
                    queue.append(member)
                }
            }

            var targets: [pid_t: TimeInterval?] = [:]
            var cursor = 0
            while cursor < queue.count {
                let current = queue[cursor]
                cursor += 1
                guard current > 0, current != hostPID, targets[current] == nil, !isForeign(current) else {
                    continue
                }
                targets[current] = table.startTimeByPID[current]
                if let children = table.childrenByPPID[current] {
                    queue.append(contentsOf: children)
                }
            }

            var pgids = Set<pid_t>()
            for targetPID in targets.keys {
                if targetPID != hostPGID,
                   targetPID != hostPID,
                   let members = table.pidsByPGID[targetPID],
                   !members.isEmpty,
                   !members.contains(hostPID) {
                    pgids.insert(targetPID)
                }
            }
            return (targets, pgids)
        }

        private static func survivingTargets(
            rootPID: pid_t,
            expectedRootStartTime: TimeInterval?,
            capturedTargets: [pid_t: TimeInterval?],
            capturedPGIDs: Set<pid_t>,
            hostPID: pid_t,
            hostPGID: pid_t
        ) -> (targets: [pid_t: TimeInterval?], pgids: Set<pid_t>) {
            let table = ProcessTreeSampler.readProcessTable()
            var surviving: [pid_t: TimeInterval?] = [:]

            for (pid, expectedStart) in capturedTargets {
                guard pid > 0, pid != hostPID, table.parentByPID[pid] != nil else { continue }
                if let expectedStart,
                   let actualStart = table.startTimeByPID[pid],
                   abs(actualStart - expectedStart) > 2.0 {
                    continue
                }
                surviving[pid] = table.startTimeByPID[pid] ?? expectedStart
            }

            // Also pick up any grandchildren spawned between SIGTERM and escalation.
            let fresh = collectSubtreeTargets(
                rootPID: rootPID,
                expectedRootStartTime: expectedRootStartTime,
                table: table,
                hostPID: hostPID,
                hostPGID: hostPGID
            )
            for (pid, startTime) in fresh.targets where surviving[pid] == nil {
                surviving[pid] = startTime
            }

            var survivingPGIDs = Set<pid_t>()
            for pgid in capturedPGIDs.union(fresh.pgids) {
                guard pgid > 0, pgid != hostPGID, pgid != hostPID,
                      let members = table.pidsByPGID[pgid],
                      !members.isEmpty,
                      !members.contains(hostPID) else {
                    continue
                }
                if members.contains(where: { surviving[$0] != nil }) {
                    survivingPGIDs.insert(pgid)
                }
            }
            return (surviving, survivingPGIDs)
        }

        private static func signalTargets(
            targets: [pid_t: TimeInterval?],
            pgids: Set<pid_t>,
            signal: Int32,
            hostPID: pid_t,
            hostPGID: pid_t
        ) {
            for pgid in pgids where pgid > 0 && pgid != hostPGID && pgid != hostPID {
                _ = kill(-pgid, signal)
            }
            for pid in targets.keys where pid > 0 && pid != hostPID {
                _ = kill(pid, signal)
            }
        }
    }

    /// The tail of stderr, used to explain a non-zero exit.
    private final class StderrTail: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()

        func append(_ chunk: Data) {
            lock.lock()
            defer { lock.unlock() }
            data.append(chunk)
            if data.count > 8192 { data.removeFirst(data.count - 8192) }
        }

        var text: String {
            lock.lock()
            defer { lock.unlock() }
            return String(data: data, encoding: .utf8) ?? ""
        }
    }
}
