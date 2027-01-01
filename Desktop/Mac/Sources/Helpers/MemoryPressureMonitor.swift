#if os(macOS)
import AppKit
import AdeckHUD
import Foundation
import OSLog

@_silgen_name("malloc_default_zone")
private func malloc_default_zone_ptr() -> UnsafeMutableRawPointer?

@_silgen_name("malloc_zone_pressure_relief")
private func malloc_zone_pressure_relief_ptr(
    _ zone: UnsafeMutableRawPointer?,
    _ goal: UInt
) -> UInt

/// Proactively reclaims idle background GPU render targets, empty allocator
/// pages, and (under elevated pressure) idle Agent tabs using a hardware-aware,
/// user-configurable memory threshold.
@MainActor
final class MemoryPressureMonitor {
    static let shared = MemoryPressureMonitor()

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier!,
        category: "memory-pressure")

    private static let pollInterval: TimeInterval = 30
    private static let idleBackgroundSwapChainSeconds: TimeInterval = 30
    private static let backgroundTabIdleSeconds: TimeInterval = 60
    private static let reliefCooldown: TimeInterval = 60
    private static let idleAllocatorReliefCooldown: TimeInterval = 120
    private static let acceleratedHibernationIdleMinutes = 10

    private var pressureSource: DispatchSourceMemoryPressure?
    private var pollTimer: Timer?
    private var settingsObserver: NSObjectProtocol?
    private var lastReliefAt: Date = .distantPast
    private var lastHardReliefAt: Date = .distantPast
    private var lastIdleAllocatorReliefAt: Date = .distantPast
    private var lastLoggedFootprintMB = 0

    private enum ReliefTier {
        case soft
        case hard
    }

    private struct ReliefResult {
        let allocatorMB: Int
        let renderTargetsRequested: Int
        let hibernatedTabs: Int

        static let none = ReliefResult(
            allocatorMB: 0,
            renderTargetsRequested: 0,
            hibernatedTabs: 0
        )
    }

    func start() {
        stop()

        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: .main)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.handleMemoryPressure()
            }
        }
        source.resume()
        pressureSource = source

        settingsObserver = NotificationCenter.default.addObserver(
            forName: MemoryReclamationSettings.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.lastReliefAt = .distantPast
                self?.lastHardReliefAt = .distantPast
                self?.checkFootprint()
            }
        }

        let timer = Timer(timeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.checkFootprint()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        checkFootprint()
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil
        pressureSource?.cancel()
        pressureSource = nil
        if let settingsObserver {
            NotificationCenter.default.removeObserver(settingsObserver)
            self.settingsObserver = nil
        }
    }

    private func handleMemoryPressure() {
        let footprint = HangDiagnostics.physFootprintMB()
        let released = relieveMemoryPressure(
            tier: .hard,
            reason: "system pressure",
            footprintMB: footprint)
        Self.logger.warning(
            """
            memory pressure footprint_mb=\(footprint, privacy: .public) \
            allocator_released_mb=\(released.allocatorMB, privacy: .public) \
            render_targets_requested=\(released.renderTargetsRequested, privacy: .public) \
            hibernated_tabs=\(released.hibernatedTabs, privacy: .public)
            """)
    }

    /// Proactively releases unused swap-chain buffers (`clear_last_target: false`,
    /// preserving each tab's last presented frame for zero-flash tab switching)
    /// for hidden background tabs regardless of the high-RAM pressure threshold,
    /// and periodically returns empty allocator pages off the main thread.
    @discardableResult
    func reclaimIdleBackgroundResources(now: Date = Date()) -> Int {
        var seen = Set<ObjectIdentifier>()
        var released = NSApp.windows.reduce(into: 0) { count, window in
            guard let controller = window.windowController as? BaseTerminalController else {
                return
            }
            guard seen.insert(ObjectIdentifier(controller)).inserted else { return }
            count += controller.releaseIdleBackgroundRenderTargets(
                idleSeconds: Self.idleBackgroundSwapChainSeconds,
                now: now
            )
        }
        released += ALManager.shared.releaseHiddenLauncherRenderTargets()

        let shouldTrimAllocator = released > 0
            || now.timeIntervalSince(lastIdleAllocatorReliefAt) >= Self.idleAllocatorReliefCooldown
        if shouldTrimAllocator {
            lastIdleAllocatorReliefAt = now
            Task.detached(priority: .utility) {
                _ = malloc_zone_pressure_relief_ptr(malloc_default_zone_ptr(), 0)
            }
        }
        return released
    }

    private func checkFootprint() {
        _ = reclaimIdleBackgroundResources()

        let softThresholdMB = MemoryReclamationSettings.effectiveThresholdMB()
        guard softThresholdMB > 0 else { return }

        let hardThresholdMB = MemoryReclamationSettings.effectiveHardThresholdMB()
        let footprint = HangDiagnostics.physFootprintMB()
        guard footprint > 0 else { return }

        if hardThresholdMB > 0 && footprint >= hardThresholdMB {
            let released = relieveMemoryPressure(
                tier: .hard,
                reason: "hard footprint threshold",
                footprintMB: footprint)
            if released.allocatorMB > 0 || released.renderTargetsRequested > 0 || released.hibernatedTabs > 0
                || abs(footprint - lastLoggedFootprintMB) >= 250 {
                Self.logger.warning(
                    """
                    high footprint footprint_mb=\(footprint, privacy: .public) \
                    hard_threshold_mb=\(hardThresholdMB, privacy: .public) \
                    terminals=\(TerminalController.all.count, privacy: .public) \
                    allocator_released_mb=\(released.allocatorMB, privacy: .public) \
                    render_targets_requested=\(released.renderTargetsRequested, privacy: .public) \
                    hibernated_tabs=\(released.hibernatedTabs, privacy: .public)
                    """)
                lastLoggedFootprintMB = footprint
            }
        } else if footprint >= softThresholdMB {
            let released = relieveMemoryPressure(
                tier: .soft,
                reason: "soft footprint threshold",
                footprintMB: footprint)
            if released.allocatorMB > 0 || released.renderTargetsRequested > 0
                || footprint - lastLoggedFootprintMB >= 250 {
                Self.logger.info(
                    """
                    elevated footprint footprint_mb=\(footprint, privacy: .public) \
                    soft_threshold_mb=\(softThresholdMB, privacy: .public) \
                    terminals=\(TerminalController.all.count, privacy: .public) \
                    allocator_released_mb=\(released.allocatorMB, privacy: .public) \
                    render_targets_requested=\(released.renderTargetsRequested, privacy: .public)
                    """)
                lastLoggedFootprintMB = footprint
            }
        }
    }

    private func relieveMemoryPressure(
        tier: ReliefTier,
        reason: String,
        footprintMB: Int
    ) -> ReliefResult {
        let now = Date()
        switch tier {
        case .soft:
            guard now.timeIntervalSince(lastReliefAt) >= Self.reliefCooldown else { return .none }
            lastReliefAt = now
        case .hard:
            guard now.timeIntervalSince(lastHardReliefAt) >= Self.reliefCooldown else { return .none }
            lastReliefAt = now
            lastHardReliefAt = now
        }

        var seen = Set<ObjectIdentifier>()
        var renderTargets = NSApp.windows.reduce(into: 0) { count, window in
            guard let controller = window.windowController as? BaseTerminalController else {
                return
            }
            guard seen.insert(ObjectIdentifier(controller)).inserted else { return }
            switch tier {
            case .soft:
                count += controller.releaseIdleBackgroundRenderTargets(
                    idleSeconds: Self.backgroundTabIdleSeconds,
                    now: now
                )
            case .hard:
                let idleReleased = controller.releaseIdleBackgroundRenderTargets(
                    idleSeconds: Self.backgroundTabIdleSeconds,
                    now: now
                )
                count += idleReleased > 0 ? idleReleased : controller.releaseInactiveRenderTargets()
            }
        }
        renderTargets += ALManager.shared.releaseHiddenLauncherRenderTargets()
        let suspendedToolTabs = EmbeddedToolTabManager.shared.suspendInactiveTabs(keepMostRecent: 0)
        renderTargets += suspendedToolTabs
        TokenUsageTurnCache.shared.evictCleanDecodedEntries()
        AdeckDaemonStore.shared.trimNonActiveSnapshotCache()
        FileTreeSearch.invalidateCache()

        var hibernatedTabs = 0
        if tier == .hard {
            hibernatedTabs = AgentHibernationController.shared.sweep(
                now: now,
                maxIdleMinutesOverride: Self.acceleratedHibernationIdleMinutes
            )
        }

        let releasedBytes = malloc_zone_pressure_relief_ptr(malloc_default_zone_ptr(), 0)
        let releasedMB = Int(releasedBytes / UInt(1024 * 1024))
        Self.logger.info(
            """
            memory relief reason=\(reason, privacy: .public) \
            footprint_mb=\(footprintMB, privacy: .public) \
            allocator_released_mb=\(releasedMB, privacy: .public) \
            render_targets_requested=\(renderTargets, privacy: .public) \
            hibernated_tabs=\(hibernatedTabs, privacy: .public)
            """)
        return ReliefResult(
            allocatorMB: releasedMB,
            renderTargetsRequested: renderTargets,
            hibernatedTabs: hibernatedTabs)
    }
}
#endif
