#if os(macOS)
import AdeckCore
import AdeckHUD
import AppKit
import SwiftUI

/// Open-source unified macOS management workbench (`Adeck Hub`):
/// 1. System & Agents (7 primary CLIs health, hooks repair, read-only discovery inbox)
/// 2. Assets & Configs (Skills/Rules/Commands/MCP matrix + CLI config patches + 2-level switches)
/// 3. Transcripts & Whitelist (Git-fingerprint project whitelist + multimodal caps)
/// 4. Memories (layered personal memory)
/// 5. Restore & Snapshots (Dry-run diff preview, missing-secret fill-in, rolling local snapshots,
///    and optional Private Adeck Cloud Sync v2 / E2EE Secrets Vault injection)
struct AdeckHubView: View {
    enum HubTab: String, CaseIterable, Identifiable {
        case agents
        case assets
        case whitelist
        case memories
        case restore

        var id: String { rawValue }
    }

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var hub = AdeckHubStore.shared
    @ObservedObject private var cloudRegistry = CloudExtensionRegistry.shared

    @State private var selectedTab: HubTab = .agents
    @State private var assetKindFilter: String = "all"
    @State private var searchQuery = ""
    @State private var secretFillInputs: [String: String] = [:]
    @FocusState private var searchFocused: Bool

    private var highlight: Color {
        AdeckHighlight.accent(for: colorScheme)
    }

    var body: some View {
        VStack(spacing: 0) {
            topHeader
            Divider()
            if let banner = hub.bannerMessage {
                statusStrip(banner, isError: false)
            }
            if let err = hub.errorMessage {
                statusStrip(err, isError: true)
            }
            tabBar
            Divider()
            contentArea
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .task {
            CloudExtensionBootstrap.registerIfAvailable()
            await hub.refreshAll()
        }
        .sheet(isPresented: Binding(
            get: { hub.pendingApplyPlan != nil },
            set: { if !$0 { hub.pendingApplyPlan = nil } }
        )) {
            if let plan = hub.pendingApplyPlan {
                dryRunPreviewSheet(plan)
            }
        }
    }

    private var topHeader: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(String(localized: "Adeck Hub"))
                        .font(.title3.weight(.semibold))
                    if cloudRegistry.isCloudAvailable {
                        Text(cloudRegistry.provider.providerDisplayName)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(highlight.opacity(0.18), in: Capsule())
                            .foregroundStyle(highlight)
                    }
                }
                Text(String(localized: "Local CLI Agent health, Skills/Rules/MCP distribution, Transcript whitelist, and safe snapshot Restore."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextField(String(localized: "Search…"), text: $searchQuery)
                    .textFieldStyle(.plain)
                    .frame(width: 170)
                    .focused($searchFocused)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))

            Button {
                Task { await hub.previewApply() }
            } label: {
                Label(String(localized: "Dry-Run Apply"), systemImage: "doc.text.magnifyingglass")
            }
            .buttonStyle(.borderedProminent)
            .tint(highlight)

            Button {
                Task { await hub.refreshAll() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .help(String(localized: "Refresh Adeck Hub"))
            .keyboardShortcut("r", modifiers: .command)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func statusStrip(_ message: String, isError: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(isError ? .orange : .green)
            Text(message)
                .font(.caption)
            Spacer()
            Button {
                if isError { hub.errorMessage = nil } else { hub.bannerMessage = nil }
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background((isError ? Color.orange : Color.green).opacity(0.10))
    }

    private var tabBar: some View {
        HStack(spacing: 6) {
            tabPill(.agents, title: String(localized: "System & Agents"), icon: "stethoscope")
            tabPill(.assets, title: String(localized: "Assets & Configs"), icon: "square.grid.2x2")
            tabPill(.whitelist, title: String(localized: "Transcript Whitelist"), icon: "folder.badge.gearshape")
            tabPill(.memories, title: String(localized: "Memories"), icon: "brain")
            tabPill(.restore, title: String(localized: "Restore & Snapshots"), icon: "clock.arrow.circlepath")
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    private func tabPill(_ tab: HubTab, title: String, icon: String) -> some View {
        let active = selectedTab == tab
        return Button {
            selectedTab = tab
        } label: {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(active ? .semibold : .regular))
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(active ? highlight.opacity(0.18) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                .foregroundStyle(active ? highlight : .primary)
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var contentArea: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                switch selectedTab {
                case .agents:
                    agentsHealthAndDiscoverySection
                case .assets:
                    assetsMatrixSection
                case .whitelist:
                    transcriptWhitelistSection
                case .memories:
                    memoriesSection
                case .restore:
                    restoreAndSnapshotsSection
                }
            }
            .padding(16)
        }
    }

    // MARK: - 1. System & Agents Health + Unmanaged Discovery Inbox

    private var agentsHealthAndDiscoverySection: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(String(localized: "Installed CLI Agents & Hooks Health"))
                .font(.headline)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 260), spacing: 12)], spacing: 12) {
                ForEach(hub.agentHealth) { report in
                    GroupBox {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Circle()
                                    .fill(report.installed ? Color.green : Color.secondary.opacity(0.4))
                                    .frame(width: 8, height: 8)
                                Text(report.displayName)
                                    .font(.subheadline.weight(.semibold))
                                Spacer()
                                Text(report.hooksStatus.uppercased())
                                    .font(.caption2.weight(.semibold))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(
                                        (report.hooksStatus == "ok" ? Color.green : Color.orange).opacity(0.16),
                                        in: Capsule()
                                    )
                            }
                            if let ver = report.version {
                                Text(ver)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            } else {
                                Text(report.installed ? String(localized: "Installed") : String(localized: "Not installed"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            HStack {
                                Text(String(localized: "Skills: \(report.managedSkillCount) managed / \(report.unmanagedSkillCount) unmanaged"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if report.installed && report.hooksStatus != "ok" {
                                    Button(String(localized: "Repair Hooks")) {
                                        Task { await hub.repairHooks(agent: report.agent) }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.mini)
                                }
                            }
                            ForEach(report.anomalies) { anomaly in
                                Label(anomaly.message, systemImage: "exclamationmark.triangle")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                            }
                        }
                        .padding(4)
                    }
                    .contextMenu {
                        if let path = report.configPath {
                            Button(String(localized: "Copy Config Path")) { hub.copyToPasteboard(path) }
                            Button(String(localized: "Reveal Config in Finder")) { hub.revealInFinder(path) }
                        }
                        Button(String(localized: "Repair Hooks")) {
                            Task { await hub.repairHooks(agent: report.agent) }
                        }
                    }
                }
            }

            Divider()

            HStack {
                Text(String(localized: "Unmanaged Local Asset Discovery (Read-Only)"))
                    .font(.headline)
                Spacer()
                Text(String(localized: "\(filteredDiscovered.count) discovered"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if filteredDiscovered.isEmpty {
                Text(String(localized: "No unmanaged local assets discovered."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(filteredDiscovered) { item in
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(item.title)
                                    .font(.subheadline.weight(.medium))
                                badge(item.kind, color: highlight)
                                badge(item.agent, color: .secondary)
                                badge(item.discoveryState, color: item.discoveryState == "external_symlink" ? .orange : .green)
                            }
                            Text(item.path)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if let target = item.symlinkTarget {
                                Text("→ \(target)")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                    .lineLimit(1)
                            }
                        }
                        Spacer()
                        if item.discoveryState == "external_symlink" {
                            Button(String(localized: "Keep Local Ref")) {
                                Task { await hub.adoptDiscovered(item, syncScope: "local_only", copyExternalSymlink: false) }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            Button(String(localized: "Snapshot Copy")) {
                                Task {
                                    await hub.adoptDiscovered(
                                        item,
                                        syncScope: cloudRegistry.isCloudAvailable ? "cloud_synced" : "local_only",
                                        copyExternalSymlink: true
                                    )
                                }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(highlight)
                            .controlSize(.small)
                        } else if item.discoveryState == "unmanaged_local" {
                            Button(String(localized: "Adopt")) {
                                Task { await hub.adoptDiscovered(item, syncScope: "local_only") }
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(highlight)
                            .controlSize(.small)
                        }
                    }
                    .padding(10)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    .contextMenu {
                        Button(String(localized: "Copy Path")) { hub.copyToPasteboard(item.path) }
                        Button(String(localized: "Reveal in Finder")) { hub.revealInFinder(item.path) }
                    }
                }
            }
        }
    }

    private var filteredDiscovered: [HubDiscoveredAssetDTO] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return hub.discoveredAssets.filter { item in
            guard !q.isEmpty else { return true }
            return item.title.lowercased().contains(q)
                || item.slug.lowercased().contains(q)
                || item.agent.lowercased().contains(q)
                || item.path.lowercased().contains(q)
        }
    }

    // MARK: - 2. Assets & Configs (Per-Agent Matrix + Two-Level Switches)

    private var assetsMatrixSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Picker(String(localized: "Category"), selection: $assetKindFilter) {
                    Text(String(localized: "All")).tag("all")
                    Text(String(localized: "Skills")).tag("skill")
                    Text(String(localized: "Rules")).tag("rule")
                    Text(String(localized: "Commands")).tag("command")
                    Text(String(localized: "MCP")).tag("mcp")
                    Text(String(localized: "CLI Configs")).tag("cli_config_patch")
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 520)
                Spacer()
            }

            if filteredAssets.isEmpty {
                Text(String(localized: "No managed assets yet. Adopt discovered Skills, Rules, Commands, or MCP servers from System & Agents."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(filteredAssets) { asset in
                    assetRow(asset)
                }
            }
        }
    }

    private var filteredAssets: [HubAssetRecordDTO] {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return hub.managedAssets.filter { asset in
            if assetKindFilter != "all" && asset.kind != assetKindFilter { return false }
            if q.isEmpty { return true }
            return asset.title.lowercased().contains(q) || asset.slug.lowercased().contains(q)
        }
    }

    private func assetRow(_ asset: HubAssetRecordDTO) -> some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(asset.title)
                        .font(.subheadline.weight(.semibold))
                    badge(asset.kind, color: highlight)
                    if !asset.secretPlaceholders.isEmpty {
                        badge(String(localized: "\(asset.secretPlaceholders.count) secret(s)"), color: .orange)
                    }
                    Spacer()
                    Toggle(String(localized: "Local Enabled"), isOn: Binding(
                        get: { asset.localEnabled },
                        set: { enabled in
                            var updated = asset
                            updated.localEnabled = enabled
                            Task { await hub.updateAsset(updated) }
                        }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.mini)

                    if cloudRegistry.isCloudAvailable && asset.discoveryState != "external_symlink" {
                        Toggle(String(localized: "Cloud Sync"), isOn: Binding(
                            get: { asset.syncScope == "cloud_synced" },
                            set: { synced in
                                var updated = asset
                                updated.syncScope = synced ? "cloud_synced" : "local_only"
                                Task { await hub.updateAsset(updated) }
                            }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .tint(highlight)
                    }
                }

                // Per-Agent distribution matrix across all 7 primary CLIs.
                HStack(spacing: 6) {
                    Text(String(localized: "Targets:"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    ForEach(AdeckHubStore.primaryAgents, id: \.id) { agent in
                        let selected = asset.targetAgents.contains(agent.id)
                        Button(agent.name) {
                            var updated = asset
                            if selected {
                                updated.targetAgents.removeAll { $0 == agent.id }
                            } else {
                                updated.targetAgents.append(agent.id)
                            }
                            Task { await hub.updateAsset(updated) }
                        }
                        .buttonStyle(.plain)
                        .font(.caption2.weight(selected ? .semibold : .regular))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            selected ? highlight.opacity(0.20) : Color.secondary.opacity(0.10),
                            in: Capsule()
                        )
                        .foregroundStyle(selected ? highlight : .secondary)
                    }
                }
            }
            .padding(4)
        }
        .contextMenu {
            Button(String(localized: "Copy Slug")) { hub.copyToPasteboard(asset.slug) }
            Button(String(localized: "Dry-Run Apply This Asset")) {
                Task { await hub.previewApply(assetIDs: [asset.id]) }
            }
            Divider()
            Button(String(localized: "Delete Asset"), role: .destructive) {
                Task { await hub.deleteAsset(id: asset.id) }
            }
        }
    }

    // MARK: - 3. Transcript Whitelist & Multimodal Caps

    private var transcriptWhitelistSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Transcript Directory Whitelist"))
                        .font(.headline)
                    Text(String(localized: "Cross-machine Git repo fingerprint matching. Only captures referenced input images, short videos, and small files — never scans source trees."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    pickWhitelistDirectory()
                } label: {
                    Label(String(localized: "Add Folder…"), systemImage: "folder.badge.plus")
                }
                .buttonStyle(.borderedProminent)
                .tint(highlight)
            }

            GroupBox {
                HStack(spacing: 16) {
                    Toggle(String(localized: "Global Transcript Capture"), isOn: Binding(
                        get: { hub.transcriptPolicy.globalEnabled },
                        set: { val in
                            var p = hub.transcriptPolicy
                            p.globalEnabled = val
                            Task { await hub.saveTranscriptPolicy(p) }
                        }
                    ))
                    Picker(String(localized: "Video Mode"), selection: Binding(
                        get: { hub.transcriptPolicy.videoMode },
                        set: { val in
                            var p = hub.transcriptPolicy
                            p.videoMode = val
                            Task { await hub.saveTranscriptPolicy(p) }
                        }
                    )) {
                        Text(String(localized: "Skip")).tag("skip")
                        Text(String(localized: "Thumbnail Only")).tag("thumbnail_only")
                        Text(String(localized: "Full (≤50MB)")).tag("full")
                    }
                    .frame(width: 220)
                    Spacer()
                }
                .padding(4)
            }

            if hub.transcriptPolicy.entries.isEmpty {
                Text(String(localized: "No whitelisted project directories yet."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(hub.transcriptPolicy.entries) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(entry.displayName)
                                    .font(.subheadline.weight(.semibold))
                                if entry.pinned {
                                    badge(String(localized: "Pinned"), color: highlight)
                                }
                            }
                            Text(entry.projectPath)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            if let fp = entry.gitFingerprint {
                                Text(fp)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        Toggle(String(localized: "Pin"), isOn: Binding(
                            get: { entry.pinned },
                            set: { val in
                                var copy = entry
                                copy.pinned = val
                                Task { await hub.toggleWhitelistEntry(copy) }
                            }
                        ))
                        .toggleStyle(.checkbox)
                        Toggle(String(localized: "Enabled"), isOn: Binding(
                            get: { entry.enabled },
                            set: { val in
                                var copy = entry
                                copy.enabled = val
                                Task { await hub.toggleWhitelistEntry(copy) }
                            }
                        ))
                        .toggleStyle(.switch)
                        .controlSize(.mini)
                        .tint(highlight)
                    }
                    .padding(10)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    .contextMenu {
                        Button(String(localized: "Copy Path")) { hub.copyToPasteboard(entry.projectPath) }
                        Button(String(localized: "Reveal in Finder")) { hub.revealInFinder(entry.projectPath) }
                        Divider()
                        Button(String(localized: "Remove from Whitelist"), role: .destructive) {
                            Task { await hub.removeWhitelistProject(id: entry.id) }
                        }
                    }
                }
            }
        }
    }

    // MARK: - 4. Memories

    private var memoriesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(String(localized: "Personal Memories"))
                .font(.headline)
            Text(String(localized: "Managed locally in AdeckDaemon SQLite FTS5 and synced automatically when Adeck Cloud is enabled."))
                .font(.caption)
                .foregroundStyle(.secondary)
            if cloudRegistry.isCloudAvailable {
                PersonalAIVaultView()
                    .frame(minHeight: 420)
            }
        }
    }

    // MARK: - 5. Restore, Local Snapshots & Optional Private Cloud Panel

    private var restoreAndSnapshotsSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Guided Restore & Rolling Local Snapshots"))
                        .font(.headline)
                    Text(String(localized: "Every apply or restore previews exact diffs first, snapshots existing local files, and supports one-click Time-Machine rollback."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await hub.previewApply() }
                } label: {
                    Label(String(localized: "Start Guided Restore…"), systemImage: "arrow.down.doc")
                }
                .buttonStyle(.borderedProminent)
                .tint(highlight)
            }

            if let privatePanel = CloudExtensionBootstrap.makePrivateCloudControlPanel(
                daemonBaseURLProvider: { hub.daemonEndpoint().flatMap { URL(string: $0.url) } },
                daemonTokenProvider: { hub.daemonEndpoint()?.token }
            ) {
                privatePanel
                Divider()
            }

            Text(String(localized: "Local Pre-Write Snapshots (\(hub.snapshots.count))"))
                .font(.subheadline.weight(.semibold))

            if hub.snapshots.isEmpty {
                Text(String(localized: "No local snapshots yet. A snapshot is automatically captured before any config or skill mutation."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(hub.snapshots) { snap in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(snap.reason)
                                .font(.subheadline.weight(.medium))
                            Text("\(snap.createdAt) · \(snap.fileCount) file(s)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(String(localized: "Rollback")) {
                            Task { await hub.rollbackSnapshot(id: snap.id) }
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(10)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    .contextMenu {
                        Button(String(localized: "Copy Snapshot ID")) { hub.copyToPasteboard(snap.id) }
                        Button(String(localized: "Rollback Snapshot")) {
                            Task { await hub.rollbackSnapshot(id: snap.id) }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Dry-Run Diff Preview & Missing-Secrets Sheet

    private func dryRunPreviewSheet(_ plan: HubApplyPlanDTO) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(String(localized: "Dry-Run Apply / Restore Preview"))
                    .font(.headline)
                Spacer()
                Text(String(localized: "\(plan.operations.count) change(s)"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !plan.missingSecrets.isEmpty {
                GroupBox {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(
                            String(localized: "Missing Secrets Checklist (Fill locally or unlock E2EE Secrets Vault)"),
                            systemImage: "key.fill"
                        )
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.orange)
                        ForEach(plan.missingSecrets, id: \.self) { name in
                            HStack {
                                Text("${secret:\(name)}")
                                    .font(.system(.caption, design: .monospaced))
                                    .frame(width: 220, alignment: .leading)
                                SecureField(String(localized: "Enter value…"), text: Binding(
                                    get: { secretFillInputs[name] ?? "" },
                                    set: { secretFillInputs[name] = $0 }
                                ))
                                .textFieldStyle(.roundedBorder)
                            }
                        }
                    }
                    .padding(4)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if plan.operations.isEmpty {
                        Text(String(localized: "Everything is already up to date on disk."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(plan.operations) { op in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    badge(op.op.uppercased(), color: highlight)
                                    Text(op.targetPath)
                                        .font(.system(.caption, design: .monospaced))
                                }
                                if let diff = op.diffPreview {
                                    Text(diff)
                                        .font(.system(.caption2, design: .monospaced))
                                        .textSelection(.enabled)
                                        .padding(6)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                                }
                            }
                            .padding(8)
                            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }

            HStack {
                Spacer()
                Button(String(localized: "Cancel")) {
                    hub.pendingApplyPlan = nil
                }
                .keyboardShortcut(.cancelAction)
                Button(String(localized: "Backup & Apply")) {
                    Task {
                        await hub.executeApply(
                            reason: "guided_restore",
                            secretOverrides: secretFillInputs,
                            repairHooks: true
                        )
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(highlight)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(minWidth: 640, minHeight: 460)
    }

    private func badge(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.14), in: Capsule())
            .foregroundStyle(color)
    }

    private func pickWhitelistDirectory() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            Task { await hub.addWhitelistProject(path: url.path) }
        }
    }
}
#endif
