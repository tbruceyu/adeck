import Foundation
import AdeckCore

/// Watches an Antigravity `conversation_summaries.db` (plus its `-wal` sibling
/// and parent directory) so `/rename` and generated title updates propagate to
/// tabs and sidebars without waiting for the next hook event.
final class AntigravitySummariesWatcher: @unchecked Sendable {
    private let databasePath: String
    private let queue = DispatchQueue(label: "dev.adeck.antigravity-summaries-watcher", qos: .utility)
    private let onChange: @MainActor @Sendable () -> Void

    private var directorySource: DispatchSourceFileSystemObject?
    private var databaseSource: DispatchSourceFileSystemObject?
    private var walSource: DispatchSourceFileSystemObject?
    private var debounceWorkItem: DispatchWorkItem?
    private var isStopped = false

    init(databasePath: String, onChange: @escaping @MainActor @Sendable () -> Void) {
        self.databasePath = databasePath
        self.onChange = onChange
        queue.async { [weak self] in
            self?.attachAllOnQueue()
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.stopOnQueue()
        }
    }

    deinit {
        debounceWorkItem?.cancel()
        directorySource?.cancel()
        databaseSource?.cancel()
        walSource?.cancel()
    }

    private func stopOnQueue() {
        guard !isStopped else { return }
        isStopped = true
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        directorySource?.cancel()
        directorySource = nil
        databaseSource?.cancel()
        databaseSource = nil
        walSource?.cancel()
        walSource = nil
    }

    private func attachAllOnQueue() {
        guard !isStopped else { return }
        let directoryPath = (databasePath as NSString).deletingLastPathComponent
        if directorySource == nil {
            directorySource = makeSource(path: directoryPath, mask: [.write, .rename, .delete]) { [weak self] in
                self?.reattachFileSourcesOnQueue()
                self?.scheduleNotifyOnQueue()
            }
        }
        reattachFileSourcesOnQueue()
    }

    private func reattachFileSourcesOnQueue() {
        guard !isStopped else { return }
        databaseSource?.cancel()
        databaseSource = makeSource(
            path: databasePath,
            mask: [.write, .extend, .attrib, .rename, .delete]
        ) { [weak self] in
            self?.scheduleNotifyOnQueue()
        }

        walSource?.cancel()
        walSource = makeSource(
            path: databasePath + "-wal",
            mask: [.write, .extend, .attrib, .rename, .delete]
        ) { [weak self] in
            self?.scheduleNotifyOnQueue()
        }
    }

    private func makeSource(
        path: String,
        mask: DispatchSource.FileSystemEvent,
        handler: @escaping () -> Void
    ) -> DispatchSourceFileSystemObject? {
        let fd = open(path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: mask,
            queue: queue
        )
        source.setEventHandler { [weak self] in
            guard let self, !self.isStopped else { return }
            let flags = source.data
            if flags.contains(.delete) || flags.contains(.rename) {
                self.reattachFileSourcesOnQueue()
            }
            handler()
        }
        source.setCancelHandler {
            close(fd)
        }
        source.resume()
        return source
    }

    private func scheduleNotifyOnQueue() {
        guard !isStopped else { return }
        debounceWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isStopped else { return }
            let callback = self.onChange
            Task { @MainActor in
                callback()
            }
        }
        debounceWorkItem = work
        queue.asyncAfter(deadline: .now() + .milliseconds(150), execute: work)
    }
}

/// Keeps live Google Antigravity (`agy`) session titles and run state
/// synchronized with `conversation_summaries.db`, including `/rename` changes
/// and early Esc/Ctrl+C interruptions that fire no `Stop` hook or `PLANNER_RESPONSE`.
extension AppState {
    /// Minimum quiet window before settling an active Antigravity turn from
    /// `conversation_summaries.db` when `CASCADE_RUN_STATUS_RUNNING` was never
    /// observed (guards against start-of-turn DB flush latency while catching
    /// ultra-fast <150ms cancellations).
    nonisolated static let antigravityIdleSummarySettleTime: TimeInterval = 1.5

    /// Short grace window after observing `RUNNING -> IDLE` in
    /// `conversation_summaries.db` so a normal `Stop` hook always wins first
    /// and delivers completion notifications before falling back to interrupted idle.
    nonisolated static let antigravityIdleSummaryStopGrace: TimeInterval = 0.75

    func syncAntigravityTitleWatchers() {
        let desiredPaths = Set(antigravityTitleTargetsByDatabase().keys)
        for existingPath in Array(antigravityTitleWatchers.keys) where !desiredPaths.contains(existingPath) {
            antigravityTitleWatchers.removeValue(forKey: existingPath)?.stop()
            antigravityTitleStamps.removeValue(forKey: existingPath)
            antigravityTitleReadsInFlight.remove(existingPath)
            antigravityIdleRecheckTasks.removeValue(forKey: existingPath)?.cancel()
        }
        for path in desiredPaths where antigravityTitleWatchers[path] == nil {
            antigravityTitleWatchers[path] = AntigravitySummariesWatcher(databasePath: path) { [weak self] in
                self?.refreshAntigravitySessionTitles(databasePath: path)
            }
        }
    }

    func stopAntigravityTitleWatchers() {
        for watcher in antigravityTitleWatchers.values {
            watcher.stop()
        }
        for task in antigravityIdleRecheckTasks.values {
            task.cancel()
        }
        antigravityTitleWatchers.removeAll()
        antigravityTitleStamps.removeAll()
        antigravityTitleReadsInFlight.removeAll()
        antigravityIdleRecheckTasks.removeAll()
        antigravityObservedRunningInSummary.removeAll()
        antigravityIdleObservedAt.removeAll()
    }

    func refreshAntigravitySessionTitles(databasePath targetPath: String? = nil, force: Bool = false) {
        let grouped = antigravityTitleTargetsByDatabase()
        guard !grouped.isEmpty else { return }

        let paths = targetPath.map { grouped[$0] != nil ? [$0] : [] } ?? Array(grouped.keys)
        let checkNow = Date()
        for databasePath in paths {
            guard let targets = grouped[databasePath], !targets.isEmpty else { continue }
            guard antigravityTitleReadsInFlight.insert(databasePath).inserted else { continue }

            // Bypass the file-stamp skip when an active session for this DB is
            // already waiting on an idle settle window (the DB transitioned to
            // IDLE earlier and won't be rewritten again).
            let needsIdleRecheck = targets.contains { target in
                guard let session = sessions[target.sessionId], session.status != .idle else {
                    return false
                }
                return antigravityIdleObservedAt[target.sessionId] != nil
                    || checkNow.timeIntervalSince(session.lastActivity) >= Self.antigravityIdleSummarySettleTime
            }
            let lastStamp = (force || needsIdleRecheck) ? nil : antigravityTitleStamps[databasePath]
            let stampReader = antigravityStoreStampReader
            let titlesOverride = antigravityTitlesReader
            let summariesReader = antigravitySummariesReader
            let conversationIds = targets.map(\.conversationId)

            Task.detached(priority: .utility) { [weak self] in
                let stamp = stampReader(databasePath)
                if let stamp, let lastStamp, stamp == lastStamp {
                    await MainActor.run {
                        self?.antigravityTitleReadsInFlight.remove(databasePath)
                    }
                    return
                }
                let summaries: [String: AntigravitySummaryRow]
                if let titlesOverride {
                    summaries = titlesOverride(conversationIds, databasePath).mapValues {
                        AntigravitySummaryRow(title: $0, status: nil, notFullyIdle: nil, killed: false)
                    }
                } else {
                    summaries = summariesReader(conversationIds, databasePath)
                }
                await MainActor.run {
                    guard let self else { return }
                    self.antigravityTitleReadsInFlight.remove(databasePath)
                    if let stamp {
                        self.antigravityTitleStamps[databasePath] = stamp
                    }
                    self.applyAntigravitySummaries(
                        summaries,
                        for: targets,
                        databasePath: databasePath
                    )
                }
            }
        }
    }

    func readAntigravitySummaries(
        conversationIds: [String],
        databasePath: String
    ) -> [String: AntigravitySummaryRow] {
        if let titlesOverride = antigravityTitlesReader {
            return titlesOverride(conversationIds, databasePath).mapValues {
                AntigravitySummaryRow(title: $0, status: nil, notFullyIdle: nil, killed: false)
            }
        }
        return antigravitySummariesReader(conversationIds, databasePath)
    }

    @discardableResult
    func applyAntigravityTitles(
        _ titles: [String: String],
        for targets: [(sessionId: String, conversationId: String)]
    ) -> Bool {
        let summaries = titles.mapValues {
            AntigravitySummaryRow(title: $0, status: nil, notFullyIdle: nil, killed: false)
        }
        return applyAntigravitySummaries(summaries, for: targets)
    }

    @discardableResult
    func applyAntigravitySummaries(
        _ summaries: [String: AntigravitySummaryRow],
        for targets: [(sessionId: String, conversationId: String)],
        now: Date = Date(),
        databasePath: String? = nil
    ) -> Bool {
        var didMutate = false
        var statusChanged = false
        var earliestRecheckDelay: TimeInterval?
        for target in targets {
            guard let session = sessions[target.sessionId],
                  let row = summaries[target.conversationId] else {
                continue
            }
            if let newTitle = row.title?.trimmingCharacters(in: .whitespacesAndNewlines),
               !newTitle.isEmpty {
                let previousTitle = session.sessionTitle
                let previousSource = session.sessionTitleSource
                if previousTitle != newTitle || previousSource != .antigravityTitle {
                    sessions[target.sessionId]?.sessionTitle = newTitle
                    sessions[target.sessionId]?.sessionTitleSource = .antigravityTitle
                    // Only treat an update as a manual `/rename` superseding the
                    // latest user prompt when replacing an existing summary title
                    // (not when upgrading from a first-prompt preview fallback).
                    if previousSource == .antigravityTitle,
                       let previousTitle, !previousTitle.isEmpty, previousTitle != newTitle {
                        sessions[target.sessionId]?.customTitleSupersedesPrompt = true
                    }
                    didMutate = true
                }
            } else if let preview = row.preview?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !preview.isEmpty,
                      session.sessionTitleSource != .antigravityTitle {
                if session.sessionTitle != preview || session.sessionTitleSource != .antigravityPreview {
                    sessions[target.sessionId]?.sessionTitle = preview
                    sessions[target.sessionId]?.sessionTitleSource = .antigravityPreview
                    didMutate = true
                }
            }

            // Reconcile deferred background-task completion when Antigravity's
            // background tasks finish or are killed without emitting another Stop hook.
            if session.completionDeferredForBackgroundTasks, row.isFullyIdle {
                sessions[target.sessionId]?.completionDeferredForBackgroundTasks = false
                sessions[target.sessionId]?.status = .idle
                sessions[target.sessionId]?.currentTool = nil
                sessions[target.sessionId]?.toolDescription = nil
                sessions[target.sessionId]?.turnStartedAt = nil
                sessions[target.sessionId]?.lastActivity = now
                if row.killed {
                    sessions[target.sessionId]?.interrupted = true
                    sessions[target.sessionId]?.turnEndedAt = nil
                } else {
                    sessions[target.sessionId]?.interrupted = false
                    sessions[target.sessionId]?.turnEndedAt = now
                    enqueueCompletion(target.sessionId)
                    if let completedSession = sessions[target.sessionId],
                       shouldAutoOpenPendingSurface(for: target.sessionId) {
                        AgentCompletionNotifier.notify(sessionId: target.sessionId, session: completedSession)
                    }
                }
                forgetAntigravityToolCalls(target.sessionId)
                didMutate = true
                statusChanged = true
                continue
            }

            // Reconcile active non-deferred Antigravity turns whose Esc/Ctrl+C
            // cancellation happened before `agy` created a `PLANNER_RESPONSE`
            // step (no `Stop` hook, no `CANCELED` step in `<id>.db`, only
            // `conversation_summaries.db` returning to `CASCADE_RUN_STATUS_IDLE`).
            if session.status == .idle {
                antigravityObservedRunningInSummary.remove(target.sessionId)
                antigravityIdleObservedAt.removeValue(forKey: target.sessionId)
                continue
            }

            if row.isActivelyRunning {
                antigravityObservedRunningInSummary.insert(target.sessionId)
                antigravityIdleObservedAt.removeValue(forKey: target.sessionId)
                continue
            }

            let isNativePromptWait = session.status == .waitingApproval
                && antigravityPromptSteps[target.sessionId] != nil
            let isReconcilableActive = session.status == .processing
                || session.status == .running
                || isNativePromptWait
            guard row.isFullyIdle,
                  isReconcilableActive,
                  !session.completionDeferredForBackgroundTasks,
                  session.activeSubagentCount == 0,
                  !hasPendingHookPrompt(for: target.sessionId) else {
                continue
            }

            let sawRunning = antigravityObservedRunningInSummary.contains(target.sessionId)
            let idleObservedAt = antigravityIdleObservedAt[target.sessionId] ?? now
            if antigravityIdleObservedAt[target.sessionId] == nil {
                antigravityIdleObservedAt[target.sessionId] = idleObservedAt
            }

            let requiredRemaining: TimeInterval
            if sawRunning {
                // We already observed RUNNING -> IDLE in this turn: wait only
                // briefly so a normal Stop hook always wins before settling
                // as an interrupted turn.
                requiredRemaining = max(
                    0,
                    Self.antigravityIdleSummaryStopGrace - now.timeIntervalSince(idleObservedAt)
                )
            } else {
                // Fast cancellation before the watcher observed RUNNING (or
                // start-of-turn before agy flushed RUNNING): require a short
                // quiet settle window since the turn's latest activity.
                let quietElapsed = now.timeIntervalSince(session.lastActivity)
                let turnElapsed = session.turnStartedAt.map { now.timeIntervalSince($0) } ?? quietElapsed
                let observedElapsed = min(quietElapsed, turnElapsed)
                requiredRemaining = max(0, Self.antigravityIdleSummarySettleTime - observedElapsed)
            }

            if requiredRemaining <= 0.01 {
                sessions[target.sessionId]?.status = .idle
                sessions[target.sessionId]?.interrupted = true
                sessions[target.sessionId]?.currentTool = nil
                sessions[target.sessionId]?.toolDescription = nil
                sessions[target.sessionId]?.turnStartedAt = nil
                sessions[target.sessionId]?.turnEndedAt = nil
                forgetAntigravityToolCalls(target.sessionId)
                didMutate = true
                statusChanged = true
            } else {
                earliestRecheckDelay = earliestRecheckDelay.map { min($0, requiredRemaining) }
                    ?? requiredRemaining
            }
        }

        if let databasePath {
            if let delay = earliestRecheckDelay {
                scheduleAntigravityIdleRecheck(after: delay + 0.05, databasePath: databasePath)
            } else {
                antigravityIdleRecheckTasks.removeValue(forKey: databasePath)?.cancel()
            }
        }

        if didMutate {
            scheduleSave()
        }
        if statusChanged {
            refreshDerivedState()
        }
        return didMutate
    }

    private func hasPendingHookPrompt(for sessionId: String) -> Bool {
        permissionQueue.contains { $0.event.sessionId == sessionId }
            || questionQueue.contains { $0.event.sessionId == sessionId }
            || (terminalPromptQueues[sessionId]?.isEmpty == false)
    }

    private func scheduleAntigravityIdleRecheck(after delay: TimeInterval, databasePath: String) {
        antigravityIdleRecheckTasks.removeValue(forKey: databasePath)?.cancel()
        let clampedDelay = max(0.1, min(delay, 5.0))
        antigravityIdleRecheckTasks[databasePath] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(clampedDelay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.antigravityIdleRecheckTasks.removeValue(forKey: databasePath)
                self.refreshAntigravitySessionTitles(databasePath: databasePath, force: true)
            }
        }
    }

    private func antigravityTitleTargetsByDatabase() -> [String: [(sessionId: String, conversationId: String)]] {
        var grouped: [String: [(sessionId: String, conversationId: String)]] = [:]
        for (sessionId, session) in sessions {
            guard !session.isRemote,
                  SessionSnapshot.normalizedSupportedSource(session.source) == "google-antigravity" else {
                continue
            }
            let conversationId = session.providerSessionId ?? sessionId
            guard !conversationId.isEmpty else { continue }
            let databasePath = AntigravityLineageReader.summariesDatabasePath(transcriptPath: session.transcriptPath)
            grouped[databasePath, default: []].append((sessionId: sessionId, conversationId: conversationId))
        }
        return grouped
    }
}
