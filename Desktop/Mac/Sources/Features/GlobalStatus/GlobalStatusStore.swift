#if os(macOS)
import AppKit
import AdeckHUD
import AdeckCore
import Combine
import Foundation

/// Active tab inside the unified Global Status floating panel.
enum GlobalStatusTab: String, CaseIterable, Identifiable, Sendable {
    case quota
    case resources

    var id: String { rawValue }
}

/// Resource metric currently displayed in the alternating titlebar capsule slot.
enum TitlebarResourceMetric: String, Equatable, Sendable {
    case memory
    case cpu

    func toggled() -> Self {
        self == .memory ? .cpu : .memory
    }
}

/// Central coordinator for Global Status (Keep Awake, Agent Quota, and Resource Usage).
@MainActor
final class GlobalStatusStore: ObservableObject {
    static let shared = GlobalStatusStore()

    private enum DefaultsKey {
        static let quotaDisplayMode = "globalStatus.quota.displayMode"
        static let quotaMetricMode = "globalStatus.quota.metricMode"
    }

    private static let startupFetchDelaySeconds: UInt64 = 2
    private static let quotaAutoRefreshInterval: TimeInterval = 300
    private static let quotaOpenStaleThreshold: TimeInterval = 60
    private static let quotaWakeStaleThreshold: TimeInterval = 120
    private static let localSummaryStaleThreshold: TimeInterval = 60
    static let titlebarResourceRotationInterval: TimeInterval = 4.0

    let keepAwake: KeepAwakeController
    let resourceMonitor: GlobalResourceMonitor

    @Published var selectedTab: GlobalStatusTab = .quota {
        didSet {
            guard selectedTab != oldValue else { return }
            resourceMonitor.setDetailedMode(isPanelOpen && selectedTab == .resources)
            if isPanelOpen && selectedTab == .quota {
                refreshQuotaIfStale()
                refreshLocalSummariesIfStale()
            }
        }
    }

    @Published var quotaDisplayMode: QuotaDisplayMode {
        didSet {
            guard quotaDisplayMode != oldValue else { return }
            defaults.set(quotaDisplayMode.rawValue, forKey: DefaultsKey.quotaDisplayMode)
        }
    }

    @Published var quotaMetricMode: QuotaMetricMode {
        didSet {
            guard quotaMetricMode != oldValue else { return }
            defaults.set(quotaMetricMode.rawValue, forKey: DefaultsKey.quotaMetricMode)
        }
    }

    @Published private(set) var quotaSnapshots: [QuotaProviderSnapshot] = []
    @Published private(set) var otherLocalSummaries: [QuotaLocalSummary] = []
    @Published private(set) var isRefreshingQuota: Bool = false
    @Published private(set) var lastQuotaRefreshAt: Date?
    @Published private(set) var isPanelOpen: Bool = false
    /// Alternates between Memory and CPU on a single shared timer across all windows.
    @Published private(set) var titlebarResourceMetric: TitlebarResourceMetric = .memory
    /// Quota provider corresponding to the currently focused terminal in the main window.
    @Published var focusedProvider: QuotaProviderID?

    private let defaults: UserDefaults
    private let credentialReader: QuotaCredentialReader
    private let providers: [any QuotaProviderFetcher]

    private var started = false
    private var isSystemSleeping = false
    private var isAppActive = true
    private var quotaRefreshTask: Task<Void, Never>?
    private var startupDelayTask: Task<Void, Never>?
    private var localSummaryTask: Task<Void, Never>?
    private var lastLocalSummaryAt: Date?
    private var cachedLocalSummariesBySource: [String: QuotaLocalSummary] = [:]
    private var quotaTimer: Timer?
    private var titlebarResourceRotationTimer: Timer?
    private var sleepObservers: [NSObjectProtocol] = []
    private var appLifecycleObservers: [NSObjectProtocol] = []
    private var cancellables: Set<AnyCancellable> = []

    init(
        keepAwake: KeepAwakeController? = nil,
        resourceMonitor: GlobalResourceMonitor? = nil,
        defaults: UserDefaults = .ghostty,
        credentialReader: QuotaCredentialReader = .shared,
        providers: [any QuotaProviderFetcher]? = nil
    ) {
        self.defaults = defaults
        self.credentialReader = credentialReader
        self.keepAwake = keepAwake ?? KeepAwakeController(defaults: defaults)
        self.resourceMonitor = resourceMonitor ?? GlobalResourceMonitor()
        self.providers = providers ?? [
            CursorQuotaProvider(credentialReader: credentialReader),
            CodexQuotaProvider(),
            ClaudeQuotaProvider(credentialReader: credentialReader),
            AgyQuotaProvider(),
        ]

        if let rawDensity = defaults.string(forKey: DefaultsKey.quotaDisplayMode),
           let parsed = QuotaDisplayMode(rawValue: rawDensity) {
            self.quotaDisplayMode = parsed
        } else {
            self.quotaDisplayMode = .compact
        }

        if let rawMetric = defaults.string(forKey: DefaultsKey.quotaMetricMode),
           let parsed = QuotaMetricMode(rawValue: rawMetric) {
            self.quotaMetricMode = parsed
        } else {
            self.quotaMetricMode = .used
        }
    }

    var titlebarQuotaSummary: QuotaTitlebarSummary? {
        titlebarQuotaSummary(for: focusedProvider)
    }

    func titlebarQuotaSummary(for preferredProvider: QuotaProviderID?) -> QuotaTitlebarSummary? {
        QuotaFormatting.selectTitlebarSummary(
            from: quotaSnapshots,
            preferredProvider: preferredProvider
        )
    }

    var sortedQuotaSnapshots: [QuotaProviderSnapshot] {
        QuotaFormatting.sortSnapshots(
            quotaSnapshots,
            metricMode: quotaMetricMode,
            preferredProvider: focusedProvider
        )
    }

    // MARK: - Lifecycle

    func start() {
        guard !started else { return }
        started = true
        isAppActive = NSApp?.isActive ?? true

        keepAwake.start()
        resourceMonitor.start()
        installObservers()
        scheduleQuotaTimer()
        scheduleTitlebarResourceRotationTimer()

        startupDelayTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.startupFetchDelaySeconds * 1_000_000_000)
            guard !Task.isCancelled, let self, self.started else { return }
            self.refreshQuota(force: false)
        }
    }

    func shutdown() {
        started = false
        GlobalStatusPanelController.shared.dismiss()
        startupDelayTask?.cancel()
        startupDelayTask = nil
        quotaRefreshTask?.cancel()
        quotaRefreshTask = nil
        localSummaryTask?.cancel()
        localSummaryTask = nil
        quotaTimer?.invalidate()
        quotaTimer = nil
        titlebarResourceRotationTimer?.invalidate()
        titlebarResourceRotationTimer = nil
        cancellables.removeAll()

        let center = NSWorkspace.shared.notificationCenter
        for observer in sleepObservers {
            center.removeObserver(observer)
        }
        sleepObservers.removeAll()

        let defaultCenter = NotificationCenter.default
        for observer in appLifecycleObservers {
            defaultCenter.removeObserver(observer)
        }
        appLifecycleObservers.removeAll()

        resourceMonitor.shutdown()
        keepAwake.shutdown()
    }

    // MARK: - Panel Coordination

    func panelDidOpen() {
        isPanelOpen = true
        resourceMonitor.setDetailedMode(selectedTab == .resources)
        refreshQuotaIfStale()
        refreshLocalSummariesIfStale()
    }

    func panelDidClose() {
        isPanelOpen = false
        resourceMonitor.setDetailedMode(false)
    }

    func refreshActiveTab() {
        switch selectedTab {
        case .quota:
            refreshQuota(force: true)
            refreshLocalSummaries(force: true)
        case .resources:
            resourceMonitor.refreshNow()
        }
    }

    func toggleQuotaMetricMode() {
        quotaMetricMode = quotaMetricMode.toggled()
    }

    // MARK: - Quota Fetching

    func refreshQuotaIfStale() {
        if let last = lastQuotaRefreshAt,
           Date().timeIntervalSince(last) < Self.quotaOpenStaleThreshold {
            return
        }
        refreshQuota(force: false)
    }

    func refreshQuota(force: Bool) {
        if isRefreshingQuota {
            guard force else { return }
            quotaRefreshTask?.cancel()
        }

        if force {
            credentialReader.clearNegativeCache()
        }

        isRefreshingQuota = true
        let activeProviders = providers
        let previousByID = Dictionary(uniqueKeysWithValues: quotaSnapshots.map { ($0.id, $0) })

        quotaRefreshTask = Task { [weak self] in
            let now = Date()
            let fetched: [QuotaProviderSnapshot] = await withTaskGroup(
                of: QuotaProviderSnapshot.self
            ) { group in
                for provider in activeProviders {
                    group.addTask {
                        await provider.fetch(now: now)
                    }
                }
                var results: [QuotaProviderSnapshot] = []
                results.reserveCapacity(activeProviders.count)
                for await item in group {
                    results.append(item)
                }
                return results
            }

            guard !Task.isCancelled, let self else { return }

            let merged: [QuotaProviderSnapshot] = QuotaProviderID.allCases.compactMap { providerID in
                guard let latest = fetched.first(where: { $0.id == providerID }) else {
                    return previousByID[providerID]
                }
                let localFallback = self.cachedLocalSummariesBySource[providerID.rawValue]
                // Preserve previous live windows as `.stale` when a transient network error hits.
                if latest.state == .unavailable,
                   let previous = previousByID[providerID],
                   previous.isAvailable {
                    return previous.markedStale(at: now).withLocalFallback(localFallback)
                }
                return latest.withLocalFallback(localFallback)
            }

            self.quotaSnapshots = merged
            self.lastQuotaRefreshAt = now
            self.isRefreshingQuota = false
            self.rebuildOtherLocalSummaries()
        }
    }

    // MARK: - Local Token Summaries

    private func refreshLocalSummariesIfStale() {
        if let last = lastLocalSummaryAt,
           Date().timeIntervalSince(last) < Self.localSummaryStaleThreshold {
            return
        }
        refreshLocalSummaries(force: false)
    }

    private func refreshLocalSummaries(force: Bool) {
        if localSummaryTask != nil && !force {
            return
        }
        localSummaryTask?.cancel()
        localSummaryTask = Task.detached(priority: .utility) { [weak self] in
            let inputs = TokenUsageAggregator.collectInputs()
            let todayReport = TokenUsageAggregator.aggregate(
                inputs: inputs,
                timeRange: .today,
                selectedAgentID: nil
            )
            let weekReport = TokenUsageAggregator.aggregate(
                inputs: inputs,
                timeRange: .last7Days,
                selectedAgentID: nil
            )
            guard !Task.isCancelled else { return }

            let todayByID = Dictionary(uniqueKeysWithValues: todayReport.byAgent.map { ($0.id, $0) })
            var summaries: [String: QuotaLocalSummary] = [:]

            for week in weekReport.byAgent {
                let today = todayByID[week.id]
                summaries[week.id] = QuotaLocalSummary(
                    sourceID: week.id,
                    displayName: week.source.displayName,
                    todayTokens: today?.totalTokens ?? 0,
                    todayCostUSD: today?.estimatedCostUSD,
                    sevenDayTokens: week.totalTokens,
                    sevenDayCostUSD: week.estimatedCostUSD
                )
            }
            for today in todayReport.byAgent where summaries[today.id] == nil {
                summaries[today.id] = QuotaLocalSummary(
                    sourceID: today.id,
                    displayName: today.source.displayName,
                    todayTokens: today.totalTokens,
                    todayCostUSD: today.estimatedCostUSD,
                    sevenDayTokens: today.totalTokens,
                    sevenDayCostUSD: today.estimatedCostUSD
                )
            }

            await MainActor.run { [weak self] in
                guard let self else { return }
                self.cachedLocalSummariesBySource = summaries
                self.lastLocalSummaryAt = Date()
                self.localSummaryTask = nil
                self.quotaSnapshots = self.quotaSnapshots.map { snapshot in
                    snapshot.withLocalFallback(summaries[snapshot.id.rawValue])
                }
                self.rebuildOtherLocalSummaries()
            }
        }
    }

    private func rebuildOtherLocalSummaries() {
        let liveCoveredIDs = Set(
            quotaSnapshots
                .filter { $0.isAvailable || $0.state == .sessionExpired }
                .map { $0.id.rawValue }
        )
        otherLocalSummaries = cachedLocalSummariesBySource.values
            .filter { $0.hasData && !liveCoveredIDs.contains($0.sourceID) }
            .sorted { lhs, rhs in
                if lhs.sevenDayTokens != rhs.sevenDayTokens {
                    return lhs.sevenDayTokens > rhs.sevenDayTokens
                }
                return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
            }
    }

    // MARK: - Timers & System Observers

    private func installObservers() {
        let center = NSWorkspace.shared.notificationCenter
        sleepObservers.append(center.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isSystemSleeping = true
                self?.quotaTimer?.invalidate()
                self?.quotaTimer = nil
                self?.titlebarResourceRotationTimer?.invalidate()
                self?.titlebarResourceRotationTimer = nil
            }
        })

        sleepObservers.append(center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.started else { return }
                self.isSystemSleeping = false
                self.scheduleQuotaTimer()
                self.scheduleTitlebarResourceRotationTimer()
                if let last = self.lastQuotaRefreshAt,
                   Date().timeIntervalSince(last) >= Self.quotaWakeStaleThreshold {
                    self.refreshQuota(force: false)
                }
            }
        })

        let defaultCenter = NotificationCenter.default
        appLifecycleObservers.append(defaultCenter.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.isAppActive = false
                self?.titlebarResourceRotationTimer?.invalidate()
                self?.titlebarResourceRotationTimer = nil
            }
        })

        appLifecycleObservers.append(defaultCenter.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.started else { return }
                self.isAppActive = true
                self.scheduleTitlebarResourceRotationTimer()
            }
        })

        Publishers.Merge(
            NotificationCenter.default.publisher(for: AgentTokenLedger.didUpdateNotification),
            NotificationCenter.default.publisher(for: AdeckDaemonTokenUsageReader.didUpdateNotification)
        )
            .debounce(for: .seconds(1), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.started, !self.isSystemSleeping else { return }
                self.refreshQuotaIfStale()
                if self.isPanelOpen, self.selectedTab == .quota {
                    self.refreshLocalSummaries(force: true)
                }
            }
            .store(in: &cancellables)
    }

    private func scheduleQuotaTimer() {
        quotaTimer?.invalidate()
        quotaTimer = nil
        guard started, !isSystemSleeping else { return }

        let timer = Timer(timeInterval: Self.quotaAutoRefreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.started, !self.isSystemSleeping else { return }
                self.refreshQuota(force: false)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        quotaTimer = timer
    }

    private func scheduleTitlebarResourceRotationTimer() {
        titlebarResourceRotationTimer?.invalidate()
        titlebarResourceRotationTimer = nil
        guard started, !isSystemSleeping, isAppActive else { return }

        let timer = Timer(
            timeInterval: Self.titlebarResourceRotationInterval,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.started, !self.isSystemSleeping, self.isAppActive else { return }
                self.advanceTitlebarResourceMetric()
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        titlebarResourceRotationTimer = timer
    }

    func advanceTitlebarResourceMetric() {
        guard resourceMonitor.snapshot.totalCPUPercent != nil else {
            if titlebarResourceMetric != .memory {
                titlebarResourceMetric = .memory
            }
            return
        }
        titlebarResourceMetric = titlebarResourceMetric.toggled()
    }
}
#endif
