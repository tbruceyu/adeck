import AdeckCore
import Foundation
import os.log

/// A single prompt staged on the Mac Host because the target terminal could not
/// accept immediate PTY injection (overlay open, interactive prompt, user draft,
/// pending launch, or `host_queue` policy while busy).
public struct HostQueuedAgentMessage: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let text: String
    public let mode: AgentDeliveryMode
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        text: String,
        mode: AgentDeliveryMode,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.text = text
        self.mode = mode
        self.createdAt = createdAt
    }

    public var previewLine: String {
        let firstLine = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty }) ?? text.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(firstLine.prefix(120))
    }
}

/// Snapshot of a live terminal surface's Host-staged input queue and why
/// immediate delivery is currently paused.
public struct HostAgentQueueSnapshot: Equatable, Sendable {
    public let surfaceID: String
    public let items: [HostQueuedAgentMessage]
    public let blockReason: TerminalInputBlockReason?
    public let blockDetail: String?

    public init(
        surfaceID: String,
        items: [HostQueuedAgentMessage],
        blockReason: TerminalInputBlockReason?,
        blockDetail: String?
    ) {
        self.surfaceID = surfaceID
        self.items = items
        self.blockReason = blockReason
        self.blockDetail = blockDetail
    }

    public var canDismissOverlay: Bool {
        !items.isEmpty && blockReason?.canDismissWithEscape == true
    }
}

/// Outcome of submitting a prompt through the Mac Host 4-layer guarded pipeline.
public enum HostAgentDeliveryResult: Equatable, Sendable {
    /// Delivered immediately into the live terminal (`submitted`, `terminal_queued`, `steered`).
    case delivered(delivery: String)
    /// Safely staged in the Mac Host queue (`HostAgentInputQueueStore`).
    case staged(reason: TerminalInputBlockReason, detail: String?, itemID: UUID)
    /// Rejected because the target session is unavailable or queue is full.
    case rejected(code: String)
}

/// Single Source of Truth for Host-staged Agent prompts across macOS and iOS.
/// Lives on the Mac Host so iOS can background or disconnect immediately after
/// submitting a prompt.
@MainActor
public final class HostAgentInputQueueStore: ObservableObject {
    public static let shared = HostAgentInputQueueStore()
    public static let maxQueuedPerSurface = 20

    @Published public private(set) var snapshotsBySurface: [String: HostAgentQueueSnapshot] = [:]

    public init() {}

    public func snapshot(forSurfaceID surfaceID: String) -> HostAgentQueueSnapshot? {
        snapshotsBySurface[surfaceID]
    }

    public var nonEmptySurfaceIDs: [String] {
        snapshotsBySurface.values
            .filter { !$0.items.isEmpty }
            .map(\.surfaceID)
    }

    @discardableResult
    public func enqueue(
        surfaceID: String,
        text: String,
        mode: AgentDeliveryMode,
        blockReason: TerminalInputBlockReason?,
        blockDetail: String?,
        prioritizeFront: Bool = false
    ) -> HostQueuedAgentMessage? {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }

        var items = snapshotsBySurface[surfaceID]?.items ?? []
        guard items.count < Self.maxQueuedPerSurface else { return nil }

        let item = HostQueuedAgentMessage(text: normalized, mode: mode)
        if prioritizeFront {
            items.insert(item, at: 0)
        } else {
            items.append(item)
        }
        snapshotsBySurface[surfaceID] = HostAgentQueueSnapshot(
            surfaceID: surfaceID,
            items: items,
            blockReason: blockReason,
            blockDetail: blockDetail
        )
        return item
    }

    public func peekNext(surfaceID: String) -> HostQueuedAgentMessage? {
        snapshotsBySurface[surfaceID]?.items.first
    }

    @discardableResult
    public func popNext(surfaceID: String) -> HostQueuedAgentMessage? {
        guard let current = snapshotsBySurface[surfaceID], !current.items.isEmpty else {
            return nil
        }
        var items = current.items
        let first = items.removeFirst()
        if items.isEmpty {
            snapshotsBySurface.removeValue(forKey: surfaceID)
        } else {
            snapshotsBySurface[surfaceID] = HostAgentQueueSnapshot(
                surfaceID: surfaceID,
                items: items,
                blockReason: current.blockReason,
                blockDetail: current.blockDetail
            )
        }
        return first
    }

    public func requeueFront(
        surfaceID: String,
        item: HostQueuedAgentMessage,
        blockReason: TerminalInputBlockReason?,
        blockDetail: String?
    ) {
        var items = snapshotsBySurface[surfaceID]?.items ?? []
        if !items.contains(where: { $0.id == item.id }) {
            items.insert(item, at: 0)
        }
        snapshotsBySurface[surfaceID] = HostAgentQueueSnapshot(
            surfaceID: surfaceID,
            items: items,
            blockReason: blockReason,
            blockDetail: blockDetail
        )
    }

    @discardableResult
    public func remove(surfaceID: String, id: UUID) -> HostQueuedAgentMessage? {
        guard let current = snapshotsBySurface[surfaceID],
              let idx = current.items.firstIndex(where: { $0.id == id }) else {
            return nil
        }
        var items = current.items
        let removed = items.remove(at: idx)
        if items.isEmpty {
            snapshotsBySurface.removeValue(forKey: surfaceID)
        } else {
            snapshotsBySurface[surfaceID] = HostAgentQueueSnapshot(
                surfaceID: surfaceID,
                items: items,
                blockReason: current.blockReason,
                blockDetail: current.blockDetail
            )
        }
        return removed
    }

    public func clear(surfaceID: String) {
        snapshotsBySurface.removeValue(forKey: surfaceID)
    }

    public func updateBlockState(
        surfaceID: String,
        reason: TerminalInputBlockReason?,
        detail: String?
    ) {
        guard let current = snapshotsBySurface[surfaceID], !current.items.isEmpty else {
            return
        }
        guard current.blockReason != reason || current.blockDetail != detail else { return }
        snapshotsBySurface[surfaceID] = HostAgentQueueSnapshot(
            surfaceID: surfaceID,
            items: current.items,
            blockReason: reason,
            blockDetail: detail
        )
    }

    public func pruneDeadSurfaces(activeSurfaceIDs: Set<String>) {
        let stale = snapshotsBySurface.keys.filter { !activeSurfaceIDs.contains($0) }
        for key in stale {
            snapshotsBySurface.removeValue(forKey: key)
        }
    }
}

// MARK: - ChannelCoordinator Guarded Delivery & Host Queue Coordination

extension ChannelCoordinator {
    private static let hostQueueLog = Logger(subsystem: "dev.adeck.mac", category: "host-input-queue")

    /// Guarded delivery entry point shared by macOS local Drawer/Visual Agent
    /// and iOS/remote actions. Always evaluates the 4-layer guard before writing
    /// any bytes to the PTY; stages safely in `HostAgentInputQueueStore` when
    /// blocked or when `busyQueue == .hostQueue`.
    func deliverOrStageMessage(
        _ rawText: String,
        to agent: ChannelAgentSnapshot,
        mode: AgentDeliveryMode,
        allowHostStaging: Bool = true,
        now: Date = Date()
    ) -> HostAgentDeliveryResult {
        let text = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return .rejected(code: "invalid_agent_message")
        }

        if pendingRemoteLaunchTasks[agent.surfaceID] != nil {
            guard allowHostStaging else { return .rejected(code: "agent_busy") }
            guard let item = HostAgentInputQueueStore.shared.enqueue(
                surfaceID: agent.surfaceID,
                text: text,
                mode: mode,
                blockReason: .pendingLaunch,
                blockDetail: "Agent is starting up",
                prioritizeFront: mode == .steer
            ) else {
                return .rejected(code: "host_queue_full")
            }
            ensureHostQueueDrainLoopRunning()
            publishRemoteSnapshot()
            return .staged(reason: .pendingLaunch, detail: "Agent is starting up", itemID: item.id)
        }

        let policy = AgentInteractiveInputPolicyRegistry.policy(for: agent.source)
        let isBusy = agent.status != .idle

        // If the agent is busy and configured for host-side queueing (rather than
        // direct terminal queue), stage in the Mac Host queue so iOS can disconnect
        // safely and the Mac delivers automatically once idle.
        guard let submitKey = policy.submitKey(isBusy: isBusy, mode: mode) else {
            guard allowHostStaging else { return .rejected(code: "agent_busy") }
            guard let item = HostAgentInputQueueStore.shared.enqueue(
                surfaceID: agent.surfaceID,
                text: text,
                mode: mode,
                blockReason: .agentBusyHostQueue,
                blockDetail: "Waiting for current turn to finish",
                prioritizeFront: false
            ) else {
                return .rejected(code: "host_queue_full")
            }
            ensureHostQueueDrainLoopRunning()
            publishRemoteSnapshot()
            return .staged(
                reason: .agentBusyHostQueue,
                detail: "Waiting for current turn to finish",
                itemID: item.id
            )
        }

        // Preserve FIFO ordering behind any already-staged items for this surface
        // unless the user explicitly triggers immediate Steer.
        if mode != .steer,
           let existing = HostAgentInputQueueStore.shared.snapshot(forSurfaceID: agent.surfaceID),
           !existing.items.isEmpty {
            guard allowHostStaging else { return .rejected(code: "agent_busy") }
            guard let item = HostAgentInputQueueStore.shared.enqueue(
                surfaceID: agent.surfaceID,
                text: text,
                mode: mode,
                blockReason: existing.blockReason,
                blockDetail: existing.blockDetail,
                prioritizeFront: false
            ) else {
                return .rejected(code: "host_queue_full")
            }
            ensureHostQueueDrainLoopRunning()
            drainHostInputQueues()
            publishRemoteSnapshot()
            return .staged(
                reason: existing.blockReason ?? .agentBusyHostQueue,
                detail: existing.blockDetail,
                itemID: item.id
            )
        }

        // Layer 1 & Layer 2: Pre-send process, hook, and viewport readiness gate.
        let readiness = assessTerminalReadiness(for: agent, policy: policy)
        if case .blocked(let reason, let detail) = readiness {
            Self.hostQueueLog.notice(
                "Blocked direct terminal delivery (agent=\(agent.source, privacy: .public) reason=\(reason.rawValue, privacy: .public) detail=\(detail ?? "", privacy: .public))"
            )
            guard allowHostStaging else {
                return .rejected(code: "terminal_input_blocked:\(reason.rawValue)")
            }
            guard let item = HostAgentInputQueueStore.shared.enqueue(
                surfaceID: agent.surfaceID,
                text: text,
                mode: mode,
                blockReason: reason,
                blockDetail: detail,
                prioritizeFront: mode == .steer
            ) else {
                return .rejected(code: "host_queue_full")
            }
            ensureHostQueueDrainLoopRunning()
            publishRemoteSnapshot()
            return .staged(reason: reason, detail: detail, itemID: item.id)
        }

        // Ready: inject directly into the live terminal with the resolved submit key.
        guard dispatchTerminalDelivery(text: text, to: agent, submitKey: submitKey) else {
            return .rejected(code: "agent_input_rejected")
        }

        if AgentConversationResetCommand.isConversationResetCommand(text) {
            handleDeliveredConversationReset(forSurfaceID: agent.surfaceID, refreshImmediately: true)
        } else if !isBusy {
            remoteSubmissionDeadlines[agent.sessionID] = now.addingTimeInterval(2)
        }
        let deliveryLabel: String
        if isBusy {
            deliveryLabel = mode == .steer ? "steered" : "terminal_queued"
        } else {
            deliveryLabel = "submitted"
        }
        return .delivered(delivery: deliveryLabel)
    }

    private func handleDeliveredConversationReset(
        forSurfaceID surfaceID: String,
        refreshImmediately: Bool
    ) {
        guard !surfaceID.isEmpty else { return }
        noteConversationReset(
            forSurfaceID: surfaceID,
            resetAppState: true,
            refreshImmediately: refreshImmediately
        )
        NotificationCenter.default.post(
            name: .agentSessionStateDidChange,
            object: AdeckHUDManager.shared,
            userInfo: [Notification.Name.agentSessionSurfaceIDsKey: [surfaceID]]
        )
    }

    /// Local macOS convenience wrapper that resolves the live `ChannelAgentSnapshot`
    /// for a terminal surface and runs the exact same guarded Host pipeline.
    func deliverOrStageLocalMessage(
        _ text: String,
        surfaceID: String,
        mode: AgentDeliveryMode
    ) -> HostAgentDeliveryResult {
        if agents.first(where: { $0.surfaceID == surfaceID }) == nil {
            refreshSnapshots()
        }
        guard let agent = agents.first(where: { $0.surfaceID == surfaceID }) else {
            return .rejected(code: "agent_not_found")
        }
        return deliverOrStageMessage(text, to: agent, mode: mode, allowHostStaging: true)
    }

    /// User explicitly confirmed dismissing a blocking terminal overlay (such as
    /// `/tasks`, `/model`, or `/diff`) with `Esc` and flushing the staged queue.
    @discardableResult
    func dismissOverlayAndFlushHostQueue(forSurfaceID surfaceID: String) -> ChannelRemoteActionOutcome {
        guard let agent = agents.first(where: { $0.surfaceID == surfaceID }) else {
            return .rejected(code: "agent_not_found")
        }
        return dismissOverlayAndFlushHostQueue(for: agent)
    }

    @discardableResult
    func dismissOverlayAndFlushHostQueue(for agent: ChannelAgentSnapshot) -> ChannelRemoteActionOutcome {
        guard let snapshot = HostAgentInputQueueStore.shared.snapshot(forSurfaceID: agent.surfaceID),
              !snapshot.items.isEmpty else {
            return .rejected(code: "host_queue_empty")
        }
        // Send a raw Escape byte to close the overlay without marking a running
        // turn as user-interrupted.
        let sentEsc = integration.sendAgentKeys?(
            agent.coreSurfaceID,
            agent.foregroundPID,
            agent.agentPID,
            "\u{1B}"
        ) == true
        guard sentEsc else {
            return .rejected(code: "agent_input_rejected")
        }

        let targetSurfaceID = agent.surfaceID
        Task { @MainActor [weak self] in
            // Attempt up to 2 Escape presses (e.g. nested overlay) with strict
            // Layer 2 verification before flushing any staged text.
            for attempt in 0..<2 {
                try? await Task.sleep(for: .milliseconds(220))
                guard let self else { return }
                guard let liveAgent = self.agents.first(where: { $0.surfaceID == targetSurfaceID }) else {
                    return
                }
                let policy = AgentInteractiveInputPolicyRegistry.policy(for: liveAgent.source)
                let readiness = self.assessTerminalReadiness(for: liveAgent, policy: policy)
                if case .ready = readiness {
                    self.drainHostInputQueues()
                    self.publishRemoteSnapshot()
                    return
                }
                if case .blocked(let reason, let detail) = readiness {
                    HostAgentInputQueueStore.shared.updateBlockState(
                        surfaceID: targetSurfaceID,
                        reason: reason,
                        detail: detail
                    )
                    if attempt == 0 && reason.canDismissWithEscape {
                        _ = self.integration.sendAgentKeys?(
                            liveAgent.coreSurfaceID,
                            liveAgent.foregroundPID,
                            liveAgent.agentPID,
                            "\u{1B}"
                        )
                        continue
                    }
                    self.publishRemoteSnapshot()
                    return
                }
            }
        }
        return .accepted(delivery: "overlay_dismiss_requested")
    }

    @discardableResult
    func removeHostQueuedItem(surfaceID: String, id: UUID?) -> ChannelRemoteActionOutcome {
        if let id {
            guard HostAgentInputQueueStore.shared.remove(surfaceID: surfaceID, id: id) != nil else {
                return .rejected(code: "host_queue_item_not_found")
            }
        } else {
            HostAgentInputQueueStore.shared.clear(surfaceID: surfaceID)
        }
        stopHostQueueDrainLoopIfEmpty()
        publishRemoteSnapshot()
        return .accepted(delivery: "host_queue_removed")
    }

    /// Promotes a prompt that is already sitting in the CLI's native terminal
    /// queue (for example Antigravity's `▸ ... (alt+m to send immediately)`)
    /// by sending the standalone promote keystroke without re-pasting text.
    @discardableResult
    func promoteTerminalQueue(forSurfaceID surfaceID: String) -> ChannelRemoteActionOutcome {
        if agents.first(where: { $0.surfaceID == surfaceID }) == nil {
            refreshSnapshots()
        }
        guard let agent = agents.first(where: { $0.surfaceID == surfaceID }) else {
            return .rejected(code: "agent_not_found")
        }
        return promoteTerminalQueue(for: agent)
    }

    @discardableResult
    func promoteTerminalQueue(for agent: ChannelAgentSnapshot) -> ChannelRemoteActionOutcome {
        let policy = AgentInteractiveInputPolicyRegistry.policy(for: agent.source)
        guard let promoteKey = policy.terminalQueuePromoteKey else {
            return .rejected(code: "unsupported_terminal_queue_promote")
        }
        guard agent.status != .idle else {
            return .rejected(code: "agent_not_busy")
        }
        let readiness = assessTerminalReadiness(for: agent, policy: policy)
        if case .blocked(let reason, _) = readiness {
            return .rejected(code: "terminal_input_blocked:\(reason.rawValue)")
        }
        let rawKeyBytes: String
        switch promoteKey {
        case .altM:
            rawKeyBytes = "\u{1B}m"
        case .enter:
            rawKeyBytes = "\r"
        case .tab:
            rawKeyBytes = "\t"
        }
        let sent = integration.sendAgentKeys?(
            agent.coreSurfaceID,
            agent.foregroundPID,
            agent.agentPID,
            rawKeyBytes
        ) == true
        return sent
            ? .accepted(delivery: "steered")
            : .rejected(code: "agent_input_rejected")
    }

    /// Evaluates Layer 1 & Layer 2 readiness for a live agent surface.
    func assessTerminalReadiness(
        for agent: ChannelAgentSnapshot,
        policy: AgentInteractiveInputPolicy
    ) -> TerminalInputReadiness {
        let hasActiveHookPrompt = agent.hookSessionID.map { hookID in
            prompts.contains(where: { $0.sessionID == hookID })
        } ?? false
        let viewport = integration.readAgentScreen?(
            agent.coreSurfaceID,
            agent.foregroundPID,
            agent.agentPID
        )
        return TerminalInputGuard.assessReadiness(
            viewportText: viewport,
            policy: policy,
            agentStatus: agent.status,
            hasActiveHookPrompt: hasActiveHookPrompt
        )
    }

    /// Dispatches pasted text + target submit key to the host integration.
    func dispatchTerminalDelivery(
        text: String,
        to agent: ChannelAgentSnapshot,
        submitKey: AgentSubmitKey
    ) -> Bool {
        if let deliver = integration.deliverAgentMessage {
            return deliver(
                agent.coreSurfaceID,
                agent.foregroundPID,
                agent.agentPID,
                text,
                submitKey
            )
        }
        // Fallback for unit-test harnesses that only wire `sendAgentMessage`.
        if submitKey == .enter {
            return integration.sendAgentMessage?(
                agent.coreSurfaceID,
                agent.foregroundPID,
                agent.agentPID,
                text
            ) == true
        }
        return false
    }

    /// Attempts to flush the next staged item for every surface with a non-empty
    /// Host queue whenever the terminal is ready.
    func drainHostInputQueues(now: Date = Date()) {
        let store = HostAgentInputQueueStore.shared
        let activeSurfaceIDs = Set(agents.map(\.surfaceID))
        store.pruneDeadSurfaces(activeSurfaceIDs: activeSurfaceIDs)

        let surfaceIDs = store.nonEmptySurfaceIDs
        guard !surfaceIDs.isEmpty else {
            stopHostQueueDrainLoopIfEmpty()
            return
        }

        var stateChanged = false
        for surfaceID in surfaceIDs {
            guard let agent = agents.first(where: { $0.surfaceID == surfaceID }),
                  let next = store.peekNext(surfaceID: surfaceID) else {
                continue
            }

            if pendingRemoteLaunchTasks[surfaceID] != nil {
                store.updateBlockState(surfaceID: surfaceID, reason: .pendingLaunch, detail: "Agent is starting up")
                continue
            }

            let policy = AgentInteractiveInputPolicyRegistry.policy(for: agent.source)
            let isBusy = agent.status != .idle
            guard let submitKey = policy.submitKey(isBusy: isBusy, mode: next.mode) else {
                store.updateBlockState(
                    surfaceID: surfaceID,
                    reason: .agentBusyHostQueue,
                    detail: "Waiting for current turn to finish"
                )
                continue
            }

            // Respect brief post-submit cooldown when flushing idle-only host_queue items
            // back-to-back so two prompts don't merge before the CLI transitions to busy.
            if !isBusy,
               let deadline = remoteSubmissionDeadlines[agent.sessionID],
               deadline > now {
                continue
            }

            let readiness = assessTerminalReadiness(for: agent, policy: policy)
            switch readiness {
            case .blocked(let reason, let detail):
                let prev = store.snapshot(forSurfaceID: surfaceID)
                store.updateBlockState(surfaceID: surfaceID, reason: reason, detail: detail)
                if prev?.blockReason != reason || prev?.blockDetail != detail {
                    stateChanged = true
                }
            case .ready:
                guard let popped = store.popNext(surfaceID: surfaceID) else { continue }
                let delivered = dispatchTerminalDelivery(
                    text: popped.text,
                    to: agent,
                    submitKey: submitKey
                )
                if delivered {
                    if AgentConversationResetCommand.isConversationResetCommand(popped.text) {
                        handleDeliveredConversationReset(
                            forSurfaceID: agent.surfaceID,
                            refreshImmediately: false
                        )
                    } else if !isBusy {
                        remoteSubmissionDeadlines[agent.sessionID] = now.addingTimeInterval(2.5)
                    }
                    stateChanged = true
                } else {
                    store.requeueFront(
                        surfaceID: surfaceID,
                        item: popped,
                        blockReason: .notAtMainComposer,
                        blockDetail: "Terminal temporarily rejected input"
                    )
                }
            }
        }

        stopHostQueueDrainLoopIfEmpty()
        if stateChanged {
            publishRemoteSnapshot()
        }
    }

    func hostQueueSnapshotFields(for agent: ChannelAgentSnapshot) -> [String: Any] {
        let policy = AgentInteractiveInputPolicyRegistry.policy(for: agent.source)
        var fields: [String: Any] = [
            "supports_native_steer": policy.supportsNativeSteer,
            "supports_terminal_queue": policy.supportsTerminalBusyQueue,
            "supports_terminal_queue_promote": policy.supportsTerminalQueuePromote,
        ]
        if let snapshot = HostAgentInputQueueStore.shared.snapshot(forSurfaceID: agent.surfaceID),
           !snapshot.items.isEmpty {
            fields["host_queued_count"] = snapshot.items.count
            fields["host_queued_items"] = snapshot.items.map { item -> [String: Any] in
                [
                    "id": item.id.uuidString,
                    "preview": item.previewLine,
                    "mode": item.mode.rawValue,
                ]
            }
            if let reason = snapshot.blockReason {
                fields["host_queue_block_reason"] = reason.rawValue
            }
            if let detail = snapshot.blockDetail, !detail.isEmpty {
                fields["host_queue_block_detail"] = detail
            }
            fields["host_queue_can_dismiss_overlay"] = snapshot.canDismissOverlay
        }
        return fields
    }
}
