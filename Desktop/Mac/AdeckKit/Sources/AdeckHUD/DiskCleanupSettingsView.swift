import AppKit
import AdeckCore
import SwiftUI

// MARK: - Disk Cleanup View Model

@MainActor
final class DiskCleanupStore: ObservableObject {
    @Published private(set) var snapshot: AdeckDiskUsageSnapshot?
    @Published var autoCleanupEnabled: Bool = false
    @Published var ttlDays: Int = 7
    @Published private(set) var isLoading: Bool = false
    @Published private(set) var isUpdatingConfig: Bool = false
    @Published private(set) var isCleaning: Bool = false
    @Published var errorMessage: String?
    @Published var statusBanner: String?

    private var hasLoadedOnce = false

    func loadIfNeeded() async {
        guard !hasLoadedOnce else { return }
        await refresh()
    }

    func refresh() async {
        isLoading = true
        errorMessage = nil
        do {
            let usage = try await AdeckDaemonStoreClient.fetchDiskUsage()
            snapshot = usage
            autoCleanupEnabled = usage.runtimeHomeAutoCleanupEnabled
            ttlDays = usage.runtimeHomeTTLDays > 0 ? usage.runtimeHomeTTLDays : 7
            hasLoadedOnce = true
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    func setAutoCleanupEnabled(_ enabled: Bool) async {
        let previous = autoCleanupEnabled
        autoCleanupEnabled = enabled
        isUpdatingConfig = true
        errorMessage = nil
        do {
            let updated = try await AdeckDaemonStoreClient.updateRuntimeHomeAutoCleanup(
                enabled: enabled,
                ttlDays: enabled ? ttlDays : nil
            )
            autoCleanupEnabled = updated.enabled
            if updated.ttlDays > 0 {
                ttlDays = updated.ttlDays
            }
            if let existing = snapshot {
                snapshot = AdeckDiskUsageSnapshot(
                    dataDir: existing.dataDir,
                    totalBytes: existing.totalBytes,
                    reclaimableBytes: existing.reclaimableBytes,
                    runtimeHomeAutoCleanupEnabled: updated.enabled,
                    runtimeHomeTTLDays: updated.ttlDays,
                    categories: existing.categories
                )
            }
        } catch {
            autoCleanupEnabled = previous
            errorMessage = error.localizedDescription
        }
        isUpdatingConfig = false
    }

    func setTTLDays(_ days: Int) async {
        let previous = ttlDays
        ttlDays = days
        isUpdatingConfig = true
        errorMessage = nil
        do {
            let updated = try await AdeckDaemonStoreClient.updateRuntimeHomeAutoCleanup(
                ttlDays: days
            )
            autoCleanupEnabled = updated.enabled
            ttlDays = updated.ttlDays > 0 ? updated.ttlDays : days
        } catch {
            ttlDays = previous
            errorMessage = error.localizedDescription
        }
        isUpdatingConfig = false
    }

    func cleanup(targets: [AdeckDiskCleanupTarget]) async {
        guard !targets.isEmpty else { return }
        isCleaning = true
        errorMessage = nil
        statusBanner = nil
        do {
            let result = try await AdeckDaemonStoreClient.cleanupDiskUsage(targets: targets)
            snapshot = result.usage
            autoCleanupEnabled = result.usage.runtimeHomeAutoCleanupEnabled
            if result.usage.runtimeHomeTTLDays > 0 {
                ttlDays = result.usage.runtimeHomeTTLDays
            }
            let freed = formatDiskBytes(result.freedBytes)
            if result.removedCount > 0 {
                statusBanner = String(
                    format: L10n.shared["disk_cleanup_result_freed"],
                    result.removedCount,
                    freed
                )
            } else if !result.skipped.isEmpty {
                statusBanner = L10n.shared["disk_cleanup_result_nothing_removed"]
            }
        } catch {
            errorMessage = error.localizedDescription
        }
        isCleaning = false
    }
}

// MARK: - Formatting & Palette Helpers

private func formatDiskBytes(_ bytes: UInt64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB]
    return formatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))))
}

private func formatRelativeTimestamp(_ iso: String?) -> String? {
    guard let iso, !iso.isEmpty else { return nil }
    let parser = ISO8601DateFormatter()
    parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let fallbackParser = ISO8601DateFormatter()
    guard let date = parser.date(from: iso) ?? fallbackParser.date(from: iso) else {
        return nil
    }
    let rel = RelativeDateTimeFormatter()
    rel.unitsStyle = .abbreviated
    return rel.localizedString(for: date, relativeTo: Date())
}

private func categoryColor(for id: String) -> Color {
    switch id {
    case "runtime_homes": return .blue
    case "logs": return .orange
    case "worktrees": return .teal
    case "attachments": return .pink
    case "database": return .purple
    case "bot_workspaces": return .green
    case "other_data": return .gray
    default: return .secondary
    }
}

private func categoryIcon(for id: String) -> String {
    switch id {
    case "runtime_homes": return "folder.badge.gearshape"
    case "logs": return "doc.text"
    case "worktrees": return "arrow.triangle.branch"
    case "attachments": return "paperclip"
    case "database": return "cylinder.split.1x2"
    case "bot_workspaces": return "cpu"
    case "other_data": return "shippingbox"
    default: return "internaldrive"
    }
}

private func localizedCategoryTitle(_ category: AdeckDiskUsageCategory, l10n: L10n) -> String {
    let key = "disk_cat_\(category.id)_title"
    let localized = l10n[key]
    return localized == key ? category.title : localized
}

private func localizedCategoryDesc(_ category: AdeckDiskUsageCategory, l10n: L10n) -> String {
    let key = "disk_cat_\(category.id)_desc"
    let localized = l10n[key]
    return localized == key ? category.description : localized
}

private func revealInFinder(_ path: String) {
    let url = URL(fileURLWithPath: path)
    NSWorkspace.shared.activateFileViewerSelecting([url])
}

// MARK: - Segmented Usage Bar

private struct DiskUsageSegmentedBar: View {
    let categories: [AdeckDiskUsageCategory]
    let totalBytes: UInt64

    var body: some View {
        GeometryReader { proxy in
            let width = max(proxy.size.width, 1)
            let nonZero = categories.filter { $0.sizeBytes > 0 }
            HStack(spacing: 1.5) {
                if totalBytes == 0 || nonZero.isEmpty {
                    Capsule()
                        .fill(Color.secondary.opacity(0.18))
                } else {
                    ForEach(nonZero) { cat in
                        let fraction = Double(cat.sizeBytes) / Double(totalBytes)
                        RoundedRectangle(cornerRadius: 2, style: .continuous)
                            .fill(categoryColor(for: cat.id))
                            .frame(width: max(3, width * fraction))
                    }
                }
            }
            .clipShape(Capsule())
        }
        .frame(height: 8)
    }
}

// MARK: - Performance Page Section

struct DiskCleanupSettingsSection: View {
    @ObservedObject private var l10n = L10n.shared
    @StateObject private var store = DiskCleanupStore()
    @State private var showingSheet = false

    private let ttlOptions = [3, 7, 14, 30, 90]

    var body: some View {
        Section(l10n["performance_disk_cleanup"]) {
            Toggle(isOn: Binding(
                get: { store.autoCleanupEnabled },
                set: { newValue in
                    Task { await store.setAutoCleanupEnabled(newValue) }
                }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(l10n["disk_cleanup_auto_enabled"])
                    Text(l10n["disk_cleanup_auto_desc"])
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .disabled(store.isUpdatingConfig || store.snapshot == nil)

            if store.autoCleanupEnabled {
                Picker(selection: Binding(
                    get: { store.ttlDays },
                    set: { newValue in
                        Task { await store.setTTLDays(newValue) }
                    }
                )) {
                    ForEach(ttlOptions, id: \.self) { days in
                        Text(String(format: l10n["disk_cleanup_days_option"], days))
                            .tag(days)
                    }
                } label: {
                    Text(l10n["disk_cleanup_retention_window"])
                    Text(l10n["disk_cleanup_retention_window_desc"])
                }
                .disabled(store.isUpdatingConfig)
            }

            summaryCard
        }
        .task {
            await store.loadIfNeeded()
        }
        .sheet(isPresented: $showingSheet) {
            DiskCleanupSheet(store: store)
        }
    }

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "internaldrive.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(store.snapshot == nil ? Color.secondary : Color.blue)

                VStack(alignment: .leading, spacing: 2) {
                    if let snapshot = store.snapshot {
                        Text(String(
                            format: l10n["disk_cleanup_total_used"],
                            formatDiskBytes(snapshot.totalBytes)
                        ))
                        .font(.system(size: 11, weight: .semibold))

                        Text(String(
                            format: store.autoCleanupEnabled
                                ? l10n["disk_cleanup_reclaimable_summary_auto"]
                                : l10n["disk_cleanup_reclaimable_summary"],
                            formatDiskBytes(snapshot.reclaimableBytes)
                        ))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    } else if store.isLoading {
                        Text(l10n["disk_cleanup_scanning"])
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                    } else {
                        Text(l10n["disk_cleanup_unavailable"])
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.secondary)
                        if let err = store.errorMessage {
                            Text(err)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .lineLimit(2)
                        }
                    }
                }

                Spacer()

                if store.isLoading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button {
                        Task { await store.refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help(l10n["disk_cleanup_refresh"])
                }

                Button(l10n["disk_cleanup_manage_button"]) {
                    showingSheet = true
                    Task { await store.refresh() }
                }
                .controlSize(.small)
                .disabled(store.snapshot == nil && store.isLoading)
            }

            if let snapshot = store.snapshot {
                DiskUsageSegmentedBar(
                    categories: snapshot.categories,
                    totalBytes: snapshot.totalBytes
                )
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.secondary.opacity(0.06))
        )
    }
}

// MARK: - Interactive Disk Cleanup Sheet

private struct DiskCleanupSheet: View {
    @ObservedObject private var l10n = L10n.shared
    @ObservedObject var store: DiskCleanupStore
    @Environment(\.dismiss) private var dismiss

    @State private var selectedCategoryID: String?
    @State private var pendingDeleteTarget: (category: AdeckDiskUsageCategory, item: AdeckDiskUsageItem)?
    @State private var pendingCleanAllCategory: AdeckDiskUsageCategory?

    private var categories: [AdeckDiskUsageCategory] {
        store.snapshot?.categories ?? []
    }

    private var selectedCategory: AdeckDiskUsageCategory? {
        if let id = selectedCategoryID,
           let matched = categories.first(where: { $0.id == id }) {
            return matched
        }
        return categories.first
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if let snapshot = store.snapshot {
                VStack(alignment: .leading, spacing: 10) {
                    DiskUsageSegmentedBar(
                        categories: snapshot.categories,
                        totalBytes: snapshot.totalBytes
                    )
                    legendRow(snapshot: snapshot)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 12)
                .background(Color.secondary.opacity(0.04))

                Divider()

                if let banner = store.statusBanner {
                    HStack(spacing: 8) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        Text(banner)
                            .font(.caption)
                        Spacer()
                        Button {
                            store.statusBanner = nil
                        } label: {
                            Image(systemName: "xmark")
                                .font(.caption2)
                        }
                        .buttonStyle(.borderless)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(Color.green.opacity(0.08))
                    Divider()
                }

                if let err = store.errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(err)
                            .font(.caption)
                            .lineLimit(2)
                        Spacer()
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.08))
                    Divider()
                }

                HStack(spacing: 0) {
                    categoryList
                        .frame(width: 240)
                    Divider()
                    detailPane
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else if store.isLoading {
                Spacer()
                ProgressView(l10n["disk_cleanup_scanning"])
                Spacer()
            } else {
                Spacer()
                VStack(spacing: 10) {
                    Image(systemName: "internaldrive.trianglebadge.exclamationmark")
                        .font(.system(size: 30))
                        .foregroundStyle(.secondary)
                    Text(l10n["disk_cleanup_unavailable"])
                        .font(.headline)
                    if let err = store.errorMessage {
                        Text(err)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 360)
                    }
                    Button(l10n["disk_cleanup_refresh"]) {
                        Task { await store.refresh() }
                    }
                }
                Spacer()
            }
        }
        .frame(minWidth: 720, idealWidth: 780, minHeight: 500, idealHeight: 540)
        .onAppear {
            if selectedCategoryID == nil {
                selectedCategoryID = categories.first?.id
            }
        }
        .onChange(of: categories.map(\.id)) { _, ids in
            if selectedCategoryID == nil || !ids.contains(selectedCategoryID ?? "") {
                selectedCategoryID = ids.first
            }
        }
        .alert(
            l10n["disk_cleanup_confirm_item_title"],
            isPresented: Binding(
                get: { pendingDeleteTarget != nil },
                set: { if !$0 { pendingDeleteTarget = nil } }
            ),
            presenting: pendingDeleteTarget
        ) { target in
            Button(l10n["disk_cleanup_clean_action"], role: .destructive) {
                let req = [AdeckDiskCleanupTarget(category: target.category.id, id: target.item.id)]
                pendingDeleteTarget = nil
                Task { await store.cleanup(targets: req) }
            }
            Button(l10n["cancel"], role: .cancel) {
                pendingDeleteTarget = nil
            }
        } message: { target in
            Text(String(
                format: l10n["disk_cleanup_confirm_item_message"],
                target.item.name,
                formatDiskBytes(target.item.sizeBytes)
            ))
        }
        .alert(
            l10n["disk_cleanup_confirm_all_title"],
            isPresented: Binding(
                get: { pendingCleanAllCategory != nil },
                set: { if !$0 { pendingCleanAllCategory = nil } }
            ),
            presenting: pendingCleanAllCategory
        ) { category in
            Button(l10n["disk_cleanup_clean_all_action"], role: .destructive) {
                let targets = category.cleanableItems.map {
                    AdeckDiskCleanupTarget(category: category.id, id: $0.id)
                }
                pendingCleanAllCategory = nil
                Task { await store.cleanup(targets: targets) }
            }
            Button(l10n["cancel"], role: .cancel) {
                pendingCleanAllCategory = nil
            }
        } message: { category in
            Text(String(
                format: l10n["disk_cleanup_confirm_all_message"],
                category.cleanableItems.count,
                localizedCategoryTitle(category, l10n: l10n),
                formatDiskBytes(category.cleanableBytes)
            ))
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "internaldrive.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.blue)

            VStack(alignment: .leading, spacing: 2) {
                Text(l10n["disk_cleanup_sheet_title"])
                    .font(.headline)
                if let snapshot = store.snapshot {
                    Text(String(
                        format: l10n["disk_cleanup_sheet_subtitle"],
                        formatDiskBytes(snapshot.totalBytes),
                        formatDiskBytes(snapshot.reclaimableBytes)
                    ))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }

            Spacer()

            Button {
                Task { await store.refresh() }
            } label: {
                Label(l10n["disk_cleanup_refresh"], systemImage: "arrow.clockwise")
            }
            .disabled(store.isLoading || store.isCleaning)

            Button(l10n["disk_cleanup_done"]) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private func legendRow(snapshot: AdeckDiskUsageSnapshot) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                ForEach(snapshot.categories.filter { $0.sizeBytes > 0 }) { cat in
                    HStack(spacing: 5) {
                        Circle()
                            .fill(categoryColor(for: cat.id))
                            .frame(width: 7, height: 7)
                        Text(localizedCategoryTitle(cat, l10n: l10n))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text(formatDiskBytes(cat.sizeBytes))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.primary)
                    }
                }
            }
        }
    }

    private var categoryList: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                ForEach(categories) { category in
                    let isSelected = selectedCategory?.id == category.id
                    Button {
                        selectedCategoryID = category.id
                    } label: {
                        HStack(spacing: 9) {
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(categoryColor(for: category.id).opacity(0.16))
                                .frame(width: 26, height: 26)
                                .overlay {
                                    Image(systemName: categoryIcon(for: category.id))
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(categoryColor(for: category.id))
                                }

                            VStack(alignment: .leading, spacing: 2) {
                                Text(localizedCategoryTitle(category, l10n: l10n))
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                HStack(spacing: 5) {
                                    Text(formatDiskBytes(category.sizeBytes))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                    if !category.reclaimable {
                                        Text(l10n["disk_cleanup_protected_badge"])
                                            .font(.system(size: 9, weight: .semibold))
                                            .padding(.horizontal, 4)
                                            .padding(.vertical, 1)
                                            .background(Capsule().fill(Color.secondary.opacity(0.14)))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }

                            Spacer(minLength: 4)

                            Text("\(category.itemCount)")
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(10)
        }
    }

    @ViewBuilder
    private var detailPane: some View {
        if let category = selectedCategory {
            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(localizedCategoryTitle(category, l10n: l10n))
                                .font(.headline)
                            if !category.reclaimable {
                                Text(l10n["disk_cleanup_protected_badge"])
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.secondary.opacity(0.14)))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Text(localizedCategoryDesc(category, l10n: l10n))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 6) {
                            Text(category.path)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Button {
                                revealInFinder(category.path)
                            } label: {
                                Image(systemName: "folder")
                                    .font(.caption2)
                            }
                            .buttonStyle(.borderless)
                            .help(l10n["disk_cleanup_reveal_in_finder"])
                        }
                    }

                    Spacer()

                    if !category.cleanableItems.isEmpty {
                        Button(role: .destructive) {
                            pendingCleanAllCategory = category
                        } label: {
                            if store.isCleaning {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Text(String(
                                    format: l10n["disk_cleanup_clean_all_bytes"],
                                    formatDiskBytes(category.cleanableBytes)
                                ))
                            }
                        }
                        .controlSize(.small)
                        .disabled(store.isCleaning)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                Divider()

                if category.items.isEmpty {
                    Spacer()
                    Text(l10n["disk_cleanup_empty_category"])
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(category.items) { item in
                                itemRow(category: category, item: item)
                            }
                        }
                        .padding(14)
                    }
                }
            }
        } else {
            Spacer()
            Text(l10n["disk_cleanup_empty_category"])
                .foregroundStyle(.secondary)
            Spacer()
        }
    }

    private func itemRow(category: AdeckDiskUsageCategory, item: AdeckDiskUsageItem) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if item.protected {
                        Text(item.protectedReason ?? l10n["disk_cleanup_protected_badge"])
                            .font(.system(size: 9.5, weight: .semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.orange.opacity(0.14)))
                            .foregroundStyle(.orange)
                    }
                }

                HStack(spacing: 6) {
                    if !item.subtitle.isEmpty {
                        Text(item.subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if let rel = formatRelativeTimestamp(item.lastModifiedAt) {
                        Text("· \(rel)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            Spacer(minLength: 8)

            Text(formatDiskBytes(item.sizeBytes))
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(.secondary)

            Button {
                revealInFinder(item.path)
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
            }
            .buttonStyle(.borderless)
            .help(l10n["disk_cleanup_reveal_in_finder"])

            if item.canDelete {
                Button(l10n["disk_cleanup_clean_action"], role: .destructive) {
                    pendingDeleteTarget = (category: category, item: item)
                }
                .controlSize(.small)
                .disabled(store.isCleaning)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.secondary.opacity(0.055))
        )
    }
}
