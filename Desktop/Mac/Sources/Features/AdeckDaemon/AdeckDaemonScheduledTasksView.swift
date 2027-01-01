#if os(macOS)
import AppKit
import AdeckHUD
import SwiftUI

// MARK: - Formatting, Presets & Filtering Helpers

enum AdeckDaemonScheduleStatusFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case enabled
    case paused

    var id: String { rawValue }

    var localizedTitle: String {
        switch self {
        case .all: return String(localized: "All")
        case .enabled: return String(localized: "Active")
        case .paused: return String(localized: "Paused")
        }
    }
}

struct AdeckDaemonCronPreset: Identifiable, Equatable, Sendable {
    let id: String
    let label: String
    let cronExpr: String

    static var defaults: [AdeckDaemonCronPreset] {
        [
            .init(id: "15m", label: String(localized: "Every 15m"), cronExpr: "*/15 * * * *"),
            .init(id: "hourly", label: String(localized: "Hourly"), cronExpr: "0 * * * *"),
            .init(id: "daily-9am", label: String(localized: "Daily 09:00"), cronExpr: "0 9 * * *"),
            .init(id: "weekdays-9am", label: String(localized: "Weekdays 09:00"), cronExpr: "0 9 * * 1-5"),
            .init(id: "daily-6pm", label: String(localized: "Daily 18:00"), cronExpr: "0 18 * * *"),
            .init(id: "weekly-mon", label: String(localized: "Mon 09:00"), cronExpr: "0 9 * * 1"),
        ]
    }
}

enum AdeckDaemonScheduleFormatter {
    static let commonTimezones: [String] = [
        "local",
        "UTC",
        "Asia/Shanghai",
        "Asia/Tokyo",
        "America/Los_Angeles",
        "America/New_York",
        "Europe/London",
        "Europe/Berlin",
    ]

    static func durationLabel(_ seconds: Int) -> String {
        let clamped = max(10, seconds)
        if clamped % 86400 == 0 {
            let days = clamped / 86400
            return days == 1 ? String(localized: "1 day") : String(format: String(localized: "%lld days"), Int64(days))
        }
        if clamped % 3600 == 0 {
            let hours = clamped / 3600
            return hours == 1 ? String(localized: "1 hr") : String(format: String(localized: "%lld hrs"), Int64(hours))
        }
        if clamped % 60 == 0 {
            let mins = clamped / 60
            return String(format: String(localized: "%lldm"), Int64(mins))
        }
        return String(format: String(localized: "%llds"), Int64(clamped))
    }

    static func scheduleSummary(for job: AdeckDaemonClient.DaemonCronJob) -> String {
        switch job.scheduleKind.lowercased() {
        case "cron":
            let expr = job.cronExpr?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let tzSuffix = (job.timezone.isEmpty || job.timezone == "local") ? "" : " (\(job.timezone))"
            return expr.isEmpty ? String(localized: "Cron") : "\(expr)\(tzSuffix)"
        case "once":
            if let formatted = shortTimestamp(job.runAt) {
                return String(format: String(localized: "Once · %@"), formatted)
            }
            return String(localized: "One-shot")
        default:
            return String(format: String(localized: "Every %@"), durationLabel(job.intervalSecs))
        }
    }

    static func parseISO8601(_ raw: String?) -> Date? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: raw) { return d }
        let basic = ISO8601DateFormatter()
        basic.formatOptions = [.withInternetDateTime]
        return basic.date(from: raw)
    }

    static func shortTimestamp(_ raw: String?) -> String? {
        guard let date = parseISO8601(raw) else { return nil }
        let df = DateFormatter()
        df.dateStyle = .short
        df.timeStyle = .short
        return df.string(from: date)
    }

    static func relativeTimestamp(_ raw: String?, relativeTo now: Date = Date()) -> String? {
        guard let date = parseISO8601(raw) else { return nil }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: now)
    }

    static func durationMillisLabel(_ ms: Int64) -> String {
        if ms < 1000 {
            return "\(max(0, ms))ms"
        }
        let secs = Double(ms) / 1000.0
        if secs < 60 {
            return String(format: "%.1fs", secs)
        }
        let mins = Int(secs) / 60
        let rem = Int(secs) % 60
        return "\(mins)m \(rem)s"
    }

    static func statusColor(for status: String?) -> Color {
        switch (status ?? "").lowercased() {
        case "succeeded", "completed", "ok":
            return .green
        case "failed", "error":
            return .orange
        case "running", "in_progress":
            return AdeckHighlight.foreground
        case "canceled", "stopped":
            return .secondary
        default:
            return .secondary
        }
    }

    static func abbreviatedPath(_ path: String) -> String {
        var home = FileManager.default.homeDirectoryForCurrentUser.path
        while home.count > 1 && home.hasSuffix("/") { home.removeLast() }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~/" + path.dropFirst(home.count + 1)
        }
        return path
    }

    /// Pure filtering helper shared by the UI and automated unit tests.
    static func filterJobs(
        _ jobs: [AdeckDaemonClient.DaemonCronJob],
        scopedBotID: String? = nil,
        selectedBotFilter: String? = nil,
        statusFilter: AdeckDaemonScheduleStatusFilter = .all,
        searchText: String = "",
        botsByID: [String: VaultAgentProfile] = [:]
    ) -> [AdeckDaemonClient.DaemonCronJob] {
        let activeBotFilter = (scopedBotID ?? selectedBotFilter)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        return jobs.filter { job in
            if let activeBotFilter, !activeBotFilter.isEmpty {
                if job.effectiveBotID.lowercased() != activeBotFilter {
                    return false
                }
            }
            switch statusFilter {
            case .all: break
            case .enabled:
                if !job.enabled { return false }
            case .paused:
                if job.enabled { return false }
            }
            if !query.isEmpty {
                let boundBot = botsByID[job.effectiveBotID.lowercased()]
                let botTitle = boundBot?.title.lowercased() ?? ""
                let effectiveExec = job.executor.isEmpty
                    ? (boundBot?.defaultExecutor ?? "")
                    : job.executor
                let effectiveWorkspace = job.workspacePath.isEmpty
                    ? (boundBot?.defaultWorkspace ?? "")
                    : job.workspacePath
                let haystacks = [
                    job.name.lowercased(),
                    job.prompt.lowercased(),
                    job.effectiveBotID.lowercased(),
                    botTitle,
                    (job.cronExpr ?? "").lowercased(),
                    effectiveWorkspace.lowercased(),
                    effectiveExec.lowercased(),
                ]
                if !haystacks.contains(where: { $0.contains(query) }) {
                    return false
                }
            }
            return true
        }
    }
}

// MARK: - Editor Sheet Request

private struct ScheduledTaskEditorRequest: Identifiable {
    let id = UUID()
    let editingJob: AdeckDaemonClient.DaemonCronJob?
    let initialBotID: String
    let presetDraft: AdeckDaemonClient.DaemonCronJobDraft?
}

// MARK: - Reusable Bot-Bound Scheduled Tasks Manager View

/// Shared Bot-bound Scheduled Tasks management page mounted in:
/// 1. Bot Settings sheet (`scopedBot != nil`)
/// 2. Bots standalone window (`scopedBot == nil`)
/// 3. Settings -> Bots -> Scheduled Tasks (`scopedBot == nil`)
struct AdeckDaemonScheduledTasksManagerView: View {
    var scopedBot: VaultAgentProfile?
    var compactHeader: Bool = false
    var autoFocusSearch: Bool = false
    var onOpenSession: ((String) -> Void)?
    var onOpenBotSettings: ((VaultAgentProfile, AdeckDaemonBotSettingsTab) -> Void)?

    @ObservedObject private var store = AdeckDaemonStore.shared
    @ObservedObject private var daemon = AdeckDaemonSupervisor.shared
    @ObservedObject private var settings = AdeckDaemonSettings.shared
    @Environment(\.colorScheme) private var colorScheme

    @State private var selectedBotFilterID: String?
    @State private var statusFilter: AdeckDaemonScheduleStatusFilter = .all
    @State private var searchText: String = ""
    @State private var expandedJobIDs: Set<String> = []
    @State private var runningJobIDs: Set<String> = []
    @State private var editorRequest: ScheduledTaskEditorRequest?
    @State private var jobPendingDelete: AdeckDaemonClient.DaemonCronJob?
    @FocusState private var isSearchFocused: Bool

    private var botsByID: [String: VaultAgentProfile] {
        Dictionary(uniqueKeysWithValues: store.bots.map { ($0.id.lowercased(), $0) })
    }

    private var allRelevantJobs: [AdeckDaemonClient.DaemonCronJob] {
        if let scopedBot {
            return store.cronJobs(forBotID: scopedBot.id)
        }
        return store.cronJobs
    }

    private var filteredJobs: [AdeckDaemonClient.DaemonCronJob] {
        AdeckDaemonScheduleFormatter.filterJobs(
            store.cronJobs,
            scopedBotID: scopedBot?.id,
            selectedBotFilter: selectedBotFilterID,
            statusFilter: statusFilter,
            searchText: searchText,
            botsByID: botsByID
        )
    }

    private var enabledCount: Int {
        allRelevantJobs.filter(\.enabled).count
    }

    private var groupedByBot: [(bot: VaultAgentProfile, jobs: [AdeckDaemonClient.DaemonCronJob])] {
        let grouped = Dictionary(grouping: filteredJobs) { $0.effectiveBotID.lowercased() }
        var sections: [(bot: VaultAgentProfile, jobs: [AdeckDaemonClient.DaemonCronJob])] = []
        var visited: Set<String> = []
        for bot in store.bots {
            let key = bot.id.lowercased()
            if let jobs = grouped[key], !jobs.isEmpty {
                sections.append((bot: bot, jobs: jobs))
                visited.insert(key)
            }
        }
        for (key, jobs) in grouped.sorted(by: { $0.key < $1.key }) where !visited.contains(key) {
            let fallback = VaultAgentProfile(id: key, name: key, title: key.capitalized)
            sections.append((bot: fallback, jobs: jobs))
        }
        return sections
    }

    private var defaultBotIDForNewTask: String {
        if let scopedBot { return scopedBot.id }
        if let selectedBotFilterID, !selectedBotFilterID.isEmpty { return selectedBotFilterID }
        return store.selectedBotID.isEmpty ? "assistant" : store.selectedBotID
    }

    var body: some View {
        VStack(spacing: 0) {
            headerSection

            if scopedBot == nil && !store.bots.isEmpty {
                botFilterStrip
            }

            Divider()

            if !daemon.status.isRunning {
                daemonOfflineBanner
            }

            if filteredJobs.isEmpty {
                emptyStateView
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if scopedBot == nil && selectedBotFilterID == nil {
                            ForEach(groupedByBot, id: \.bot.id) { group in
                                botGroupSection(bot: group.bot, jobs: group.jobs)
                            }
                        } else {
                            ForEach(filteredJobs) { job in
                                taskCard(for: job, showBotBadge: scopedBot == nil)
                            }
                        }
                    }
                    .padding(compactHeader ? 14 : 18)
                }
            }
        }
        .onAppear {
            store.refreshBots()
            store.refreshDaemonChannels()
            store.refreshTargets()
            store.refreshCronJobs()
            if autoFocusSearch {
                DispatchQueue.main.async {
                    isSearchFocused = true
                }
            }
        }
        .sheet(item: $editorRequest) { request in
            AdeckDaemonScheduledTaskEditorSheet(
                editingJob: request.editingJob,
                lockedBot: scopedBot,
                initialBotID: request.initialBotID,
                presetDraft: request.presetDraft
            )
        }
        .alert(
            String(localized: "Delete Scheduled Task?"),
            isPresented: Binding(
                get: { jobPendingDelete != nil },
                set: { if !$0 { jobPendingDelete = nil } }
            )
        ) {
            Button(String(localized: "Cancel"), role: .cancel) {
                jobPendingDelete = nil
            }
            Button(String(localized: "Delete"), role: .destructive) {
                if let job = jobPendingDelete {
                    expandedJobIDs.remove(job.id)
                    store.deleteCronJob(id: job.id)
                }
                jobPendingDelete = nil
            }
        } message: {
            if let job = jobPendingDelete {
                Text(String(format: String(localized: "Delete \"%@\" and stop all future scheduled runs?"), job.name))
            }
        }
    }

    // MARK: - Header & Filter Controls

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                if !compactHeader {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 8) {
                            Image(systemName: "clock.badge.checkmark")
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                            Text(String(localized: "Scheduled Tasks"))
                                .font(.title3.weight(.semibold))
                            statusSummaryPill
                        }
                        Text(String(localized: "Recurring and one-shot tasks run directly on their bound Bot using its persona, engine, workspace, and channels."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    HStack(spacing: 8) {
                        if let scopedBot {
                            Text(String(format: String(localized: "Scheduled tasks for %@"), scopedBot.title))
                                .font(.callout.weight(.semibold))
                        } else {
                            Text(String(localized: "Bot Scheduled Tasks"))
                                .font(.callout.weight(.semibold))
                        }
                        statusSummaryPill
                    }
                }

                Spacer()

                Button {
                    store.refreshCronJobs()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help(String(localized: "Refresh Scheduled Tasks"))

                Button {
                    openCreateEditor(forBotID: defaultBotIDForNewTask)
                } label: {
                    Label(String(localized: "New Scheduled Task"), systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .tint(AdeckHighlight.solidFill)
                .controlSize(.small)
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .help(ShortcutTooltipFormatter.tooltip(String(localized: "New Scheduled Task"), shortcut: "⇧⌘N"))
            }

            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    TextField(String(localized: "Search tasks, prompts, Bots…"), text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .focused($isSearchFocused)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "Clear Search"))
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.07 : 0.05))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
                )

                Picker(String(localized: "Status Filter"), selection: $statusFilter) {
                    ForEach(AdeckDaemonScheduleStatusFilter.allCases) { filter in
                        Text(filter.localizedTitle).tag(filter)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
        }
        .padding(.horizontal, compactHeader ? 16 : 18)
        .padding(.vertical, compactHeader ? 10 : 12)
    }

    private var statusSummaryPill: some View {
        Text(
            String(
                format: String(localized: "%lld active / %lld total"),
                Int64(enabledCount),
                Int64(allRelevantJobs.count)
            )
        )
        .font(.caption2.weight(.medium))
        .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(Capsule().fill(AdeckHighlight.softFill(for: colorScheme)))
    }

    private var botFilterStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                botFilterPill(
                    title: String(localized: "All Bots"),
                    count: store.cronJobs.count,
                    bot: nil,
                    isSelected: selectedBotFilterID == nil
                ) {
                    selectedBotFilterID = nil
                }

                ForEach(store.bots) { bot in
                    let count = store.cronJobs(forBotID: bot.id).count
                    botFilterPill(
                        title: bot.title,
                        count: count,
                        bot: bot,
                        isSelected: selectedBotFilterID?.lowercased() == bot.id.lowercased()
                    ) {
                        selectedBotFilterID = bot.id
                    }
                    .contextMenu {
                        Button {
                            openCreateEditor(forBotID: bot.id)
                        } label: {
                            Label(
                                String(format: String(localized: "New Task for %@"), bot.title),
                                systemImage: "plus.circle"
                            )
                        }
                        if let onOpenBotSettings {
                            Button {
                                onOpenBotSettings(bot, .schedules)
                            } label: {
                                Label(String(localized: "Open Bot Settings…"), systemImage: "slider.horizontal.3")
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, compactHeader ? 16 : 18)
            .padding(.bottom, 10)
        }
    }

    private func botFilterPill(
        title: String,
        count: Int,
        bot: VaultAgentProfile?,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                if let bot {
                    AdeckDaemonBotAvatar(bot: bot, size: 15)
                } else {
                    Image(systemName: "square.grid.2x2")
                        .font(.system(size: 10, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                    .lineLimit(1)
                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            Capsule().fill(
                                isSelected
                                    ? AdeckHighlight.accent.opacity(0.24)
                                    : Color.primary.opacity(0.08)
                            )
                        )
                }
            }
            .foregroundStyle(isSelected ? AdeckHighlight.foreground(for: colorScheme) : .secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4.5)
            .background(
                Capsule().fill(
                    isSelected
                        ? AdeckHighlight.softFill(for: colorScheme)
                        : Color.primary.opacity(colorScheme == .dark ? 0.05 : 0.04)
                )
            )
            .overlay(
                Capsule().strokeBorder(
                    isSelected ? AdeckHighlight.accent.opacity(0.45) : Color.primary.opacity(0.08),
                    lineWidth: 0.75
                )
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }

    private var daemonOfflineBanner: some View {
        HStack(spacing: 10) {
            Image(systemName: "bolt.slash.circle.fill")
                .foregroundStyle(.orange)
            Text(String(localized: "AdeckDaemon is offline. Start the daemon so Bots can execute scheduled tasks automatically."))
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Button(String(localized: "Start Daemon")) {
                Task {
                    if await daemon.ensureRunning(timeout: 5.0) {
                        store.refreshCronJobs()
                    }
                }
            }
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.10))
    }

    // MARK: - Bot Group & Task Row

    private func botGroupSection(
        bot: VaultAgentProfile,
        jobs: [AdeckDaemonClient.DaemonCronJob]
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                AdeckDaemonBotAvatar(bot: bot, size: 22)
                Text(bot.title)
                    .font(.subheadline.weight(.semibold))
                Text(verbatim: "@\(bot.name)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                Text(
                    String(
                        format: String(localized: "%lld active"),
                        Int64(jobs.filter(\.enabled).count)
                    )
                )
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Capsule().fill(Color.primary.opacity(0.06)))

                Spacer()

                if let onOpenBotSettings {
                    Button {
                        onOpenBotSettings(bot, .schedules)
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(String(localized: "Open Bot Settings…"))
                }

                Button {
                    openCreateEditor(forBotID: bot.id)
                } label: {
                    Image(systemName: "plus.circle")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                }
                .buttonStyle(.plain)
                .help(String(format: String(localized: "New Task for %@"), bot.title))
            }
            .padding(.horizontal, 2)

            VStack(spacing: 8) {
                ForEach(jobs) { job in
                    taskCard(for: job, showBotBadge: false)
                }
            }
        }
        .padding(.bottom, 4)
    }

    private func taskCard(
        for job: AdeckDaemonClient.DaemonCronJob,
        showBotBadge: Bool
    ) -> some View {
        let boundBot = store.bot(forCronJob: job)
        let isExpanded = expandedJobIDs.contains(job.id)
        let isRunningNow = runningJobIDs.contains(job.id)
        let isTaskRunning = isRunningNow || job.lastStatus?.lowercased() == "running"
        let runs = store.cronRunsByJobID[job.id] ?? []
        let deliveryChannel = job.deliveryChannelID.flatMap { cid in
            store.daemonChannels.first(where: { $0.id == cid })
        }

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Toggle("", isOn: Binding(
                    get: { job.enabled },
                    set: { store.toggleCronJob(id: job.id, enabled: $0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .help(job.enabled ? String(localized: "Pause Scheduled Task") : String(localized: "Enable Scheduled Task"))

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(job.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(job.enabled ? .primary : .secondary)
                            .lineLimit(1)

                        if showBotBadge, let boundBot {
                            HStack(spacing: 4) {
                                AdeckDaemonBotAvatar(bot: boundBot, size: 14)
                                Text(boundBot.title)
                                    .font(.caption2.weight(.medium))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(Capsule().fill(Color.primary.opacity(0.06)))
                        }

                        scheduleBadge(for: job)

                        if let deliveryChannel {
                            if deliveryChannel.supportsCronDelivery {
                                AdeckDaemonChannelBadgePill(channel: deliveryChannel, compact: false)
                            } else {
                                HStack(spacing: 4) {
                                    Image(systemName: "exclamationmark.triangle.fill")
                                        .font(.system(size: 9))
                                    Text(String(localized: "Unsupported Delivery Channel"))
                                        .font(.caption2.weight(.medium))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Capsule().fill(Color.orange.opacity(0.14)))
                                .help(
                                    deliveryChannel.resolvedCapabilities.cronDeliveryUnsupportedReason
                                        ?? String(localized: "This channel does not support unattended scheduled notifications.")
                                )
                            }
                        }

                        if let lastStatus = job.lastStatus, !lastStatus.isEmpty {
                            HStack(spacing: 4) {
                                Circle()
                                    .fill(AdeckDaemonScheduleFormatter.statusColor(for: lastStatus))
                                    .frame(width: 5.5, height: 5.5)
                                Text(lastStatus)
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(AdeckDaemonScheduleFormatter.statusColor(for: lastStatus))
                            }
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(
                                Capsule().fill(AdeckDaemonScheduleFormatter.statusColor(for: lastStatus).opacity(0.12))
                            )
                        }
                    }

                    Text(job.prompt)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                HStack(spacing: 6) {
                    if isTaskRunning {
                        Button(role: .destructive) {
                            stopRunningTask(jobID: job.id)
                        } label: {
                            Label(String(localized: "Stop"), systemImage: "stop.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                        .controlSize(.small)
                        .help(String(localized: "Stop running scheduled task"))
                    } else {
                        Button {
                            triggerRunNow(jobID: job.id)
                        } label: {
                            Label(String(localized: "Run Now"), systemImage: "play.fill")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!daemon.status.isRunning)
                    }

                    Button {
                        toggleRuns(for: job.id)
                    } label: {
                        Label(
                            isExpanded ? String(localized: "Hide Runs") : String(localized: "Runs"),
                            systemImage: isExpanded ? "chevron.up" : "clock.arrow.circlepath"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        openEditEditor(for: job)
                    } label: {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(String(localized: "Edit Scheduled Task…"))

                    Menu {
                        taskContextMenuItems(for: job, boundBot: boundBot, isExpanded: isExpanded)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }
            }

            // Metadata footer line
            HStack(spacing: 10) {
                if let next = AdeckDaemonScheduleFormatter.relativeTimestamp(job.nextRunAt), job.enabled {
                    Label(
                        String(format: String(localized: "Next: %@"), next),
                        systemImage: "calendar.badge.clock"
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                } else if !job.enabled {
                    Label(String(localized: "Paused"), systemImage: "pause.circle")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                if let last = AdeckDaemonScheduleFormatter.relativeTimestamp(job.lastRunAt) {
                    Text(String(format: String(localized: "Last: %@"), last))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                let effectiveExecutor = job.executor.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? (boundBot?.defaultExecutor?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                        ? boundBot!.defaultExecutor!
                        : settings.driverEngineID)
                    : job.executor
                let effectiveTarget = job.targetID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? (boundBot?.defaultTargetID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                        ? boundBot!.defaultTargetID!
                        : "local")
                    : job.targetID
                let effectiveWorkspace = job.workspacePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? (boundBot?.defaultWorkspace ?? "")
                    : job.workspacePath

                Text(verbatim: "\(effectiveExecutor) · \(effectiveTarget)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)

                if !effectiveWorkspace.isEmpty {
                    Text(verbatim: AdeckDaemonScheduleFormatter.abbreviatedPath(effectiveWorkspace))
                        .font(.caption2.monospaced())
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }

                if job.mode.lowercased() == "dispatch" {
                    Text(String(localized: "Worker Dispatch"))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                Spacer()
            }

            if let lastError = job.lastError, !lastError.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Text(lastError)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                        .textSelection(.enabled)
                }
            }

            if isExpanded {
                Divider()
                runsHistoryDrawer(jobID: job.id, runs: runs)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.045 : 0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    job.enabled ? Color.primary.opacity(0.09) : Color.primary.opacity(0.05),
                    lineWidth: 0.75
                )
        )
        .opacity(job.enabled ? 1.0 : 0.76)
        .contextMenu {
            taskContextMenuItems(for: job, boundBot: boundBot, isExpanded: isExpanded)
        }
    }

    private func scheduleBadge(for job: AdeckDaemonClient.DaemonCronJob) -> some View {
        let icon: String = switch job.scheduleKind.lowercased() {
        case "cron": "clock"
        case "once": "calendar.badge.clock"
        default: "repeat"
        }
        return HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .semibold))
            Text(AdeckDaemonScheduleFormatter.scheduleSummary(for: job))
                .font(.caption2.monospaced())
                .lineLimit(1)
        }
        .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2)
        .background(Capsule().fill(AdeckHighlight.softFill(for: colorScheme)))
    }

    @ViewBuilder
    private func taskContextMenuItems(
        for job: AdeckDaemonClient.DaemonCronJob,
        boundBot: VaultAgentProfile?,
        isExpanded: Bool
    ) -> some View {
        if runningJobIDs.contains(job.id) || job.lastStatus?.lowercased() == "running" {
            Button(role: .destructive) {
                stopRunningTask(jobID: job.id)
            } label: {
                Label(String(localized: "Stop Running Task"), systemImage: "stop.circle")
            }
        } else {
            Button {
                triggerRunNow(jobID: job.id)
            } label: {
                Label(String(localized: "Run Now"), systemImage: "play.fill")
            }
            .disabled(!daemon.status.isRunning)
        }

        Button {
            openEditEditor(for: job)
        } label: {
            Label(String(localized: "Edit Scheduled Task…"), systemImage: "pencil")
        }

        Button {
            store.toggleCronJob(id: job.id, enabled: !job.enabled)
        } label: {
            Label(
                job.enabled ? String(localized: "Pause") : String(localized: "Enable"),
                systemImage: job.enabled ? "pause.circle" : "play.circle"
            )
        }

        let otherBots = store.bots.filter { $0.id.lowercased() != job.effectiveBotID.lowercased() }
        if !otherBots.isEmpty {
            Menu {
                ForEach(otherBots) { targetBot in
                    Button {
                        store.reassignCronJob(id: job.id, toBotID: targetBot.id)
                    } label: {
                        Text(targetBot.title)
                    }
                }
            } label: {
                Label(String(localized: "Move to Bot"), systemImage: "arrow.right.circle")
            }
        }

        Button {
            toggleRuns(for: job.id)
        } label: {
            Label(
                isExpanded ? String(localized: "Hide Run History") : String(localized: "Show Run History"),
                systemImage: "clock.arrow.circlepath"
            )
        }

        if let boundBot, let onOpenBotSettings {
            Button {
                onOpenBotSettings(boundBot, .profile)
            } label: {
                Label(String(localized: "Open Bot Settings…"), systemImage: "slider.horizontal.3")
            }
        }

        Divider()

        Button {
            copyToPasteboard(job.id)
        } label: {
            Label(String(localized: "Copy Task ID"), systemImage: "doc.on.doc")
        }

        Button {
            copyToPasteboard(job.prompt)
        } label: {
            Label(String(localized: "Copy Prompt"), systemImage: "text.quote")
        }

        Button {
            copyToPasteboard(AdeckDaemonScheduleFormatter.scheduleSummary(for: job))
        } label: {
            Label(String(localized: "Copy Schedule"), systemImage: "clock")
        }

        Divider()

        Button(role: .destructive) {
            jobPendingDelete = job
        } label: {
            Label(String(localized: "Delete Scheduled Task…"), systemImage: "trash")
        }
    }

    private func runsHistoryDrawer(
        jobID: String,
        runs: [AdeckDaemonClient.DaemonCronRun]
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(String(localized: "Recent Executions"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    store.loadCronRuns(jobID: jobID)
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption2)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(String(localized: "Refresh Run History"))
            }

            if runs.isEmpty {
                Text(String(localized: "No executions recorded yet. Click \"Run Now\" to test this task immediately."))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.vertical, 4)
            } else {
                ForEach(runs.prefix(8)) { run in
                    HStack(alignment: .top, spacing: 8) {
                        Circle()
                            .fill(AdeckDaemonScheduleFormatter.statusColor(for: run.status))
                            .frame(width: 6, height: 6)
                            .padding(.top, 5)

                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(run.status)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(AdeckDaemonScheduleFormatter.statusColor(for: run.status))
                                Text(AdeckDaemonScheduleFormatter.durationMillisLabel(run.durationMs))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                if run.attempt > 1 {
                                    Text(String(format: String(localized: "Attempt %lld"), Int64(run.attempt)))
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                                if let started = AdeckDaemonScheduleFormatter.shortTimestamp(run.startedAt) {
                                    Text(started)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                }
                            }

                            if let detail = (run.error?.isEmpty == false ? run.error : run.output),
                               !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Text(detail.trimmingCharacters(in: .whitespacesAndNewlines))
                                    .font(.caption2)
                                    .foregroundStyle(run.error?.isEmpty == false ? .orange : .secondary)
                                    .lineLimit(2)
                                    .textSelection(.enabled)
                            }
                        }

                        Spacer()

                        if let sessionID = run.sessionID, !sessionID.isEmpty, let onOpenSession {
                            Button(String(localized: "Open Session")) {
                                onOpenSession(sessionID)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
        }
    }

    // MARK: - Empty State

    private var emptyStateView: some View {
        VStack(spacing: 12) {
            Image(systemName: "clock.badge.checkmark")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(AdeckHighlight.foreground(for: colorScheme).opacity(0.85))

            if !searchText.isEmpty || statusFilter != .all {
                Text(String(localized: "No matching scheduled tasks"))
                    .font(.headline)
                Text(String(localized: "Try clearing the search query or switching status and Bot filters."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Button(String(localized: "Reset Filters")) {
                    searchText = ""
                    statusFilter = .all
                    selectedBotFilterID = nil
                }
                .controlSize(.small)
            } else {
                Text(
                    scopedBot != nil
                        ? String(format: String(localized: "No scheduled tasks for %@ yet"), scopedBot?.title ?? "")
                        : String(localized: "No scheduled tasks yet")
                )
                .font(.headline)

                Text(String(localized: "Bind recurring cron schedules, intervals, or one-shot reminders directly to any Bot. Each run automatically inherits that Bot's persona, engine, model, workspace, and delivery channels."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)

                Button {
                    openCreateEditor(forBotID: defaultBotIDForNewTask)
                } label: {
                    Label(String(localized: "New Scheduled Task"), systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .tint(AdeckHighlight.solidFill)
                .controlSize(.regular)

                // Quick-start templates
                HStack(spacing: 8) {
                    quickTemplateButton(
                        title: String(localized: "Weekday 09:00 Brief"),
                        icon: "sun.max",
                        draft: AdeckDaemonClient.DaemonCronJobDraft(
                            name: String(localized: "Morning Brief"),
                            agentID: defaultBotIDForNewTask,
                            scheduleKind: "cron",
                            cronExpr: "0 9 * * 1-5",
                            prompt: String(localized: "Summarize recent changes, pending tasks, and notable updates for today.")
                        )
                    )
                    quickTemplateButton(
                        title: String(localized: "Hourly Health Check"),
                        icon: "waveform.path.ecg",
                        draft: AdeckDaemonClient.DaemonCronJobDraft(
                            name: String(localized: "Hourly Health Check"),
                            agentID: defaultBotIDForNewTask,
                            scheduleKind: "interval",
                            intervalSecs: 3600,
                            cronExpr: nil,
                            prompt: String(localized: "Check repository and service health, and report only actionable issues.")
                        )
                    )
                    quickTemplateButton(
                        title: String(localized: "Weekly Summary"),
                        icon: "calendar",
                        draft: AdeckDaemonClient.DaemonCronJobDraft(
                            name: String(localized: "Weekly Summary"),
                            agentID: defaultBotIDForNewTask,
                            scheduleKind: "cron",
                            cronExpr: "0 18 * * 5",
                            prompt: String(localized: "Compile a concise weekly progress summary highlighting completed work and next week's priorities.")
                        )
                    )
                }
                .padding(.top, 4)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func quickTemplateButton(
        title: String,
        icon: String,
        draft: AdeckDaemonClient.DaemonCronJobDraft
    ) -> some View {
        Button {
            editorRequest = ScheduledTaskEditorRequest(
                editingJob: nil,
                initialBotID: defaultBotIDForNewTask,
                presetDraft: draft
            )
        } label: {
            Label(title, systemImage: icon)
                .font(.caption)
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    // MARK: - Actions

    private func openCreateEditor(forBotID botID: String) {
        editorRequest = ScheduledTaskEditorRequest(
            editingJob: nil,
            initialBotID: botID,
            presetDraft: nil
        )
    }

    private func openEditEditor(for job: AdeckDaemonClient.DaemonCronJob) {
        editorRequest = ScheduledTaskEditorRequest(
            editingJob: job,
            initialBotID: job.effectiveBotID,
            presetDraft: nil
        )
    }

    private func toggleRuns(for jobID: String) {
        if expandedJobIDs.contains(jobID) {
            expandedJobIDs.remove(jobID)
        } else {
            expandedJobIDs.insert(jobID)
            store.loadCronRuns(jobID: jobID)
        }
    }

    private func triggerRunNow(jobID: String) {
        guard !runningJobIDs.contains(jobID) else { return }
        runningJobIDs.insert(jobID)
        expandedJobIDs.insert(jobID)
        Task {
            defer { runningJobIDs.remove(jobID) }
            store.runCronJobNow(id: jobID)
            try? await Task.sleep(for: .milliseconds(900))
            store.loadCronRuns(jobID: jobID)
        }
    }

    private func stopRunningTask(jobID: String) {
        runningJobIDs.remove(jobID)
        store.stopCronJob(id: jobID)
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

// MARK: - Create / Edit Scheduled Task Sheet

struct AdeckDaemonScheduledTaskEditorSheet: View {
    let editingJob: AdeckDaemonClient.DaemonCronJob?
    let lockedBot: VaultAgentProfile?
    let initialBotID: String
    let presetDraft: AdeckDaemonClient.DaemonCronJobDraft?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var store = AdeckDaemonStore.shared
    @ObservedObject private var settings = AdeckDaemonSettings.shared

    enum ScheduleTab: String, CaseIterable, Identifiable {
        case cron
        case interval
        case once

        var id: String { rawValue }

        var title: String {
            switch self {
            case .cron: return String(localized: "Cron Expression")
            case .interval: return String(localized: "Fixed Interval")
            case .once: return String(localized: "One-Shot")
            }
        }
    }

    enum IntervalUnit: String, CaseIterable, Identifiable {
        case seconds
        case minutes
        case hours

        var id: String { rawValue }

        var multiplier: Int {
            switch self {
            case .seconds: return 1
            case .minutes: return 60
            case .hours: return 3600
            }
        }

        var label: String {
            switch self {
            case .seconds: return String(localized: "Seconds")
            case .minutes: return String(localized: "Minutes")
            case .hours: return String(localized: "Hours")
            }
        }
    }

    @State private var selectedBotID: String
    @State private var name: String
    @State private var prompt: String
    @State private var enabled: Bool
    @State private var scheduleTab: ScheduleTab
    @State private var cronExpr: String
    @State private var timezone: String
    @State private var intervalValue: Int
    @State private var intervalUnit: IntervalUnit
    @State private var runAtDate: Date
    @State private var deleteAfterRun: Bool
    @State private var retryMaxAttempts: Int
    @State private var mode: String
    @State private var workspaceOverride: String
    @State private var targetOverride: String
    @State private var executorOverride: String
    @State private var deliveryChannelID: String
    @State private var deliveryTargetID: String
    @State private var showAdvanced: Bool
    @State private var showWorkspacePopover = false
    @State private var isSaving = false
    @State private var errorText: String?
    @FocusState private var nameFocused: Bool

    init(
        editingJob: AdeckDaemonClient.DaemonCronJob?,
        lockedBot: VaultAgentProfile?,
        initialBotID: String,
        presetDraft: AdeckDaemonClient.DaemonCronJobDraft?
    ) {
        self.editingJob = editingJob
        self.lockedBot = lockedBot
        self.initialBotID = initialBotID
        self.presetDraft = presetDraft

        let botID = lockedBot?.id ?? editingJob?.effectiveBotID ?? presetDraft?.agentID ?? initialBotID
        _selectedBotID = State(initialValue: botID.isEmpty ? "assistant" : botID)
        _name = State(initialValue: editingJob?.name ?? presetDraft?.name ?? "")
        _prompt = State(initialValue: editingJob?.prompt ?? presetDraft?.prompt ?? "")
        _enabled = State(initialValue: editingJob?.enabled ?? presetDraft?.enabled ?? true)

        let rawKind = (editingJob?.scheduleKind ?? presetDraft?.scheduleKind ?? "cron").lowercased()
        let initialTab: ScheduleTab = switch rawKind {
        case "interval": .interval
        case "once": .once
        default: .cron
        }
        _scheduleTab = State(initialValue: initialTab)
        _cronExpr = State(initialValue: editingJob?.cronExpr ?? presetDraft?.cronExpr ?? "0 9 * * 1-5")
        _timezone = State(initialValue: editingJob?.timezone ?? presetDraft?.timezone ?? "local")

        let secs = max(10, editingJob?.intervalSecs ?? presetDraft?.intervalSecs ?? 3600)
        if secs % 3600 == 0 {
            _intervalValue = State(initialValue: secs / 3600)
            _intervalUnit = State(initialValue: .hours)
        } else if secs % 60 == 0 {
            _intervalValue = State(initialValue: secs / 60)
            _intervalUnit = State(initialValue: .minutes)
        } else {
            _intervalValue = State(initialValue: secs)
            _intervalUnit = State(initialValue: .seconds)
        }

        let parsedRunAt = AdeckDaemonScheduleFormatter.parseISO8601(editingJob?.runAt ?? presetDraft?.runAtISO8601)
            ?? Date().addingTimeInterval(3600)
        _runAtDate = State(initialValue: parsedRunAt)
        _deleteAfterRun = State(initialValue: editingJob?.deleteAfterRun ?? presetDraft?.deleteAfterRun ?? (initialTab == .once))
        _retryMaxAttempts = State(initialValue: max(1, min(5, editingJob?.retryMaxAttempts ?? presetDraft?.retryMaxAttempts ?? 1)))
        _mode = State(initialValue: editingJob?.mode ?? presetDraft?.mode ?? "coordinator")
        _workspaceOverride = State(initialValue: editingJob?.workspacePath ?? presetDraft?.workspacePath ?? "")
        _targetOverride = State(initialValue: editingJob?.targetID ?? presetDraft?.targetID ?? "")
        _executorOverride = State(initialValue: editingJob?.executor ?? presetDraft?.executor ?? "")
        _deliveryChannelID = State(initialValue: editingJob?.deliveryChannelID ?? presetDraft?.deliveryChannelID ?? "")
        _deliveryTargetID = State(initialValue: editingJob?.deliveryTargetID ?? presetDraft?.deliveryTargetID ?? "")

        let hasAdvanced = (editingJob?.deliveryChannelID?.isEmpty == false)
            || (editingJob?.mode.lowercased() == "dispatch")
            || ((editingJob?.retryMaxAttempts ?? 1) > 1)
        _showAdvanced = State(initialValue: hasAdvanced)
    }

    private var selectedBot: VaultAgentProfile? {
        lockedBot
            ?? store.bots.first(where: { $0.id.lowercased() == selectedBotID.lowercased() })
            ?? store.bots.first(where: { $0.id == "assistant" })
    }

    private var channelsForSelectedBot: [AdeckDaemonChannel] {
        AdeckDaemonChannel.cronDeliveryEligible(
            from: store.channels(forBotID: selectedBot?.id ?? selectedBotID)
        )
    }

    private var otherChannels: [AdeckDaemonChannel] {
        let boundIDs = Set(channelsForSelectedBot.map(\.id))
        return AdeckDaemonChannel.cronDeliveryEligible(from: store.daemonChannels)
            .filter { !boundIDs.contains($0.id) }
    }

    private var selectedDeliveryChannel: AdeckDaemonChannel? {
        let trimmed = deliveryChannelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return store.daemonChannels.first(where: { $0.id == trimmed })
    }

    private var legacyUnsupportedDeliveryChannel: AdeckDaemonChannel? {
        guard let ch = selectedDeliveryChannel, !ch.supportsCronDelivery else { return nil }
        return ch
    }

    private var hasIneligibleDeliveryChannels: Bool {
        store.daemonChannels.contains(where: { !$0.supportsCronDelivery })
    }

    private var canSubmit: Bool {
        guard !isSaving else { return false }
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return false
        }
        if scheduleTab == .cron {
            return !cronExpr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return true
    }

    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack(spacing: 10) {
                if let bot = selectedBot {
                    AdeckDaemonBotAvatar(bot: bot, size: 30)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(
                        editingJob == nil
                            ? String(localized: "New Scheduled Task")
                            : String(localized: "Edit Scheduled Task")
                    )
                    .font(.headline)
                    if let bot = selectedBot {
                        Text(String(format: String(localized: "Bound to %@ (@%@)"), bot.title, bot.name))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                Toggle(String(localized: "Enabled"), isOn: $enabled)
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)

            Divider()

            Form {
                // Section 1: Bot Binding & Task Name
                Section {
                    if let lockedBot {
                        HStack {
                            Text(String(localized: "Bound Bot"))
                            Spacer()
                            HStack(spacing: 6) {
                                AdeckDaemonBotAvatar(bot: lockedBot, size: 18)
                                Text(lockedBot.title)
                                    .font(.callout.weight(.medium))
                                Text(verbatim: "@\(lockedBot.name)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } else {
                        Picker(String(localized: "Bound Bot"), selection: $selectedBotID) {
                            ForEach(store.bots) { bot in
                                Text("\(bot.title) (@\(bot.name))").tag(bot.id)
                            }
                        }
                    }

                    if let bot = selectedBot {
                        HStack(spacing: 8) {
                            Image(systemName: "sparkles")
                                .font(.caption2)
                                .foregroundStyle(AdeckHighlight.foreground(for: colorScheme))
                            let engineLabel = bot.defaultExecutor ?? settings.driverEngineID
                            let modelLabel = bot.defaultModel.map { " · \($0)" } ?? ""
                            let wsLabel = bot.defaultWorkspace.map { AdeckDaemonScheduleFormatter.abbreviatedPath($0) } ?? String(localized: "Global Default")
                            Text(
                                String(
                                    format: String(localized: "Inherits Bot defaults: %@%@ · %@"),
                                    engineLabel,
                                    modelLabel,
                                    wsLabel
                                )
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        }
                    }

                    TextField(String(localized: "Task Name"), text: $name, prompt: Text(String(localized: "e.g. Daily Morning Brief")))
                        .focused($nameFocused)
                } header: {
                    Text(String(localized: "Bot & Identity"))
                }

                // Section 2: Prompt
                Section {
                    TextEditor(text: $prompt)
                        .font(.system(size: 12.5))
                        .frame(minHeight: 82, maxHeight: 130)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04))
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
                        )
                } header: {
                    Text(String(localized: "Prompt Instruction"))
                } footer: {
                    Text(String(localized: "Sent to the bound Bot whenever this schedule fires."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // Section 3: Schedule
                Section {
                    Picker(String(localized: "Schedule Type"), selection: $scheduleTab) {
                        ForEach(ScheduleTab.allCases) { tab in
                            Text(tab.title).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)

                    switch scheduleTab {
                    case .cron:
                        TextField(
                            String(localized: "5-Field Cron"),
                            text: $cronExpr,
                            prompt: Text(verbatim: "0 9 * * 1-5")
                        )
                        .font(.system(.body, design: .monospaced))

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(AdeckDaemonCronPreset.defaults) { preset in
                                    let selected = cronExpr.trimmingCharacters(in: .whitespacesAndNewlines) == preset.cronExpr
                                    Button(preset.label) {
                                        cronExpr = preset.cronExpr
                                    }
                                    .buttonStyle(.plain)
                                    .font(.caption)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3.5)
                                    .foregroundStyle(selected ? AdeckHighlight.foreground(for: colorScheme) : .secondary)
                                    .background(
                                        Capsule().fill(
                                            selected
                                                ? AdeckHighlight.softFill(for: colorScheme)
                                                : Color.primary.opacity(0.06)
                                        )
                                    )
                                }
                            }
                        }

                        Picker(String(localized: "Timezone"), selection: $timezone) {
                            ForEach(AdeckDaemonScheduleFormatter.commonTimezones, id: \.self) { tz in
                                Text(tz == "local" ? String(localized: "System Local Time") : tz).tag(tz)
                            }
                            if !AdeckDaemonScheduleFormatter.commonTimezones.contains(timezone) {
                                Text(timezone).tag(timezone)
                            }
                        }

                    case .interval:
                        HStack(spacing: 10) {
                            Text(String(localized: "Repeat Every"))
                            Spacer()
                            Stepper(value: $intervalValue, in: 1...999) {
                                Text("\(intervalValue)")
                                    .monospacedDigit()
                                    .frame(minWidth: 34, alignment: .trailing)
                            }
                            Picker("", selection: $intervalUnit) {
                                ForEach(IntervalUnit.allCases) { unit in
                                    Text(unit.label).tag(unit)
                                }
                            }
                            .labelsHidden()
                            .frame(width: 105)
                        }

                    case .once:
                        DatePicker(
                            String(localized: "Run At"),
                            selection: $runAtDate,
                            displayedComponents: [.date, .hourAndMinute]
                        )
                        Toggle(String(localized: "Delete task automatically after running"), isOn: $deleteAfterRun)
                    }
                } header: {
                    Text(String(localized: "Schedule"))
                }

                // Section 4: Delivery & Execution Overrides
                Section {
                    DisclosureGroup(String(localized: "Delivery & Execution Overrides"), isExpanded: $showAdvanced) {
                        Picker(
                            String(localized: "Deliver Result To"),
                            selection: Binding(
                                get: {
                                    legacyUnsupportedDeliveryChannel == nil ? deliveryChannelID : ""
                                },
                                set: { deliveryChannelID = $0 }
                            )
                        ) {
                            Text(String(localized: "Session History Only")).tag("")
                            if !channelsForSelectedBot.isEmpty {
                                Section(String(localized: "Bound to This Bot")) {
                                    ForEach(channelsForSelectedBot) { ch in
                                        Text("\(AdeckDaemonBotVisualStyle.channelShortTitle(for: ch.kind)) · \(ch.displayBotName)").tag(ch.id)
                                    }
                                }
                            }
                            if !otherChannels.isEmpty {
                                Section(String(localized: "Other Channels")) {
                                    ForEach(otherChannels) { ch in
                                        Text("\(AdeckDaemonBotVisualStyle.channelShortTitle(for: ch.kind)) · \(ch.displayBotName)").tag(ch.id)
                                    }
                                }
                            }
                        }

                        if let unsupported = legacyUnsupportedDeliveryChannel {
                            HStack(alignment: .top, spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                    .font(.caption)
                                Text(
                                    String(
                                        format: String(localized: "%@ no longer supports scheduled notifications and will be cleared to Session History Only when saved."),
                                        unsupported.displayBotName
                                    )
                                )
                                .font(.caption)
                                .foregroundStyle(.orange)
                            }
                        } else if channelsForSelectedBot.isEmpty && otherChannels.isEmpty && hasIneligibleDeliveryChannels {
                            Text(String(localized: "Only channels supporting unattended notifications (such as Feishu Bot or Webhook) can receive scheduled results. WeChat only supports replies within active chats."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        if let selectedDelivery = selectedDeliveryChannel,
                           selectedDelivery.supportsCronDelivery,
                           selectedDelivery.supportsTargetOverride {
                            TextField(
                                String(localized: "Target Chat / Group ID (Optional)"),
                                text: $deliveryTargetID,
                                prompt: Text(String(localized: "Leave blank to use channel default"))
                            )
                        }

                        Picker(String(localized: "Execution Mode"), selection: $mode) {
                            Text(String(localized: "Bound Bot Conversation (Recommended)")).tag("coordinator")
                            Text(String(localized: "Isolated Worker Dispatch")).tag("dispatch")
                        }

                        HStack(spacing: 8) {
                            Text(String(localized: "Workspace Override"))
                            Spacer()
                            Text(
                                workspaceOverride.isEmpty
                                    ? String(localized: "Inherit Bot Default")
                                    : AdeckDaemonScheduleFormatter.abbreviatedPath(workspaceOverride)
                            )
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 200, alignment: .trailing)

                            Button(String(localized: "Choose…")) {
                                showWorkspacePopover.toggle()
                            }
                            .controlSize(.small)
                            .popover(isPresented: $showWorkspacePopover, arrowEdge: .bottom) {
                                RecommendedWorkspaceDirectoryPopover(
                                    selectedPath: workspaceOverride,
                                    inheritedDefaultTitle: String(localized: "Inherit Bot Default"),
                                    inheritedDefaultSubtitle: selectedBot?.defaultWorkspace.map {
                                        AdeckDaemonScheduleFormatter.abbreviatedPath($0)
                                    } ?? settings.effectiveWorkingDirectoryDisplayPath,
                                    onSelect: { selectedPath in
                                        workspaceOverride = selectedPath
                                        showWorkspacePopover = false
                                    },
                                    onChooseFolder: {
                                        showWorkspacePopover = false
                                        DispatchQueue.main.async {
                                            let panel = NSOpenPanel()
                                            panel.canChooseDirectories = true
                                            panel.canChooseFiles = false
                                            panel.allowsMultipleSelection = false
                                            let seedPath = workspaceOverride.isEmpty
                                                ? VisualAgentSessionLauncher.defaultWorkingDirectory()
                                                : workspaceOverride
                                            panel.directoryURL = URL(fileURLWithPath: seedPath, isDirectory: true)
                                            panel.prompt = String(localized: "Choose")
                                            if panel.runModal() == .OK, let url = panel.url {
                                                let normalized = VisualAgentDirectoryCandidate.normalizedPath(url.path(percentEncoded: false))
                                                workspaceOverride = normalized
                                                ALDirectoryHistory.record(normalized)
                                            }
                                        }
                                    }
                                )
                            }

                            if !workspaceOverride.isEmpty {
                                Button(String(localized: "Reset")) {
                                    workspaceOverride = ""
                                }
                                .controlSize(.small)
                            }
                        }

                        Picker(String(localized: "CLI Engine Override"), selection: $executorOverride) {
                            Text(String(localized: "Inherit Bot Default")).tag("")
                            ForEach(ALAgentCatalog.all.filter { $0.id != "custom" }, id: \.id) { agent in
                                Text(agent.displayName).tag(agent.id)
                            }
                        }

                        if !store.targets.isEmpty {
                            Picker(String(localized: "Target Override"), selection: $targetOverride) {
                                Text(String(localized: "Inherit Bot Default")).tag("")
                                ForEach(store.targets) { target in
                                    Text("\(target.name) (\(target.kind))").tag(target.id)
                                }
                            }
                        }

                        Stepper(
                            String(format: String(localized: "Max Retry Attempts: %lld"), Int64(retryMaxAttempts)),
                            value: $retryMaxAttempts,
                            in: 1...5
                        )
                    }
                }
            }
            .formStyle(.grouped)

            Divider()

            // Footer
            HStack(spacing: 10) {
                if let errorText, !errorText.isEmpty {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.caption)
                    Text(errorText)
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(2)
                }

                Spacer()

                Button(String(localized: "Cancel")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button {
                    saveTask()
                } label: {
                    if isSaving {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(editingJob == nil ? String(localized: "Create Task") : String(localized: "Save Changes"))
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(AdeckHighlight.solidFill)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSubmit)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 560, idealWidth: 620, minHeight: 500, idealHeight: 580)
        .onAppear {
            if editingJob == nil {
                DispatchQueue.main.async {
                    nameFocused = true
                }
            }
        }
    }

    private func saveTask() {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty, !trimmedPrompt.isEmpty else {
            errorText = String(localized: "Task name and prompt are required.")
            return
        }

        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime]

        let totalIntervalSecs = max(10, intervalValue * intervalUnit.multiplier)
        let sanitizedDeliveryChannelID = AdeckDaemonChannel.sanitizedCronDeliveryChannelID(
            deliveryChannelID,
            in: store.daemonChannels
        )
        let sanitizedDeliveryTargetID = sanitizedDeliveryChannelID == nil
            ? nil
            : (deliveryTargetID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : deliveryTargetID)
        let draft = AdeckDaemonClient.DaemonCronJobDraft(
            name: trimmedName,
            agentID: lockedBot?.id ?? selectedBotID,
            scheduleKind: scheduleTab.rawValue,
            intervalSecs: totalIntervalSecs,
            cronExpr: scheduleTab == .cron ? cronExpr.trimmingCharacters(in: .whitespacesAndNewlines) : nil,
            runAtISO8601: scheduleTab == .once ? isoFormatter.string(from: runAtDate) : nil,
            timezone: timezone,
            deleteAfterRun: scheduleTab == .once ? deleteAfterRun : false,
            retryMaxAttempts: retryMaxAttempts,
            mode: mode,
            targetID: targetOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : targetOverride,
            executor: executorOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : executorOverride,
            workspacePath: workspaceOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : workspaceOverride,
            prompt: trimmedPrompt,
            deliveryChannelID: sanitizedDeliveryChannelID,
            deliveryTargetID: sanitizedDeliveryTargetID,
            deliveryTargetType: nil,
            enabled: enabled
        )

        isSaving = true
        errorText = nil
        Task {
            defer { isSaving = false }
            do {
                _ = try await store.saveCronJob(editingJobID: editingJob?.id, draft: draft)
                dismiss()
            } catch {
                errorText = error.localizedDescription
            }
        }
    }
}
#endif
