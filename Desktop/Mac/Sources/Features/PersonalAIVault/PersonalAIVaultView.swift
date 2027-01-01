#if os(macOS)
import AppKit
import AdeckHUD
import SwiftUI
import UniformTypeIdentifiers

private enum PersonalAIVaultTab: String, CaseIterable, Identifiable {
    case memories
    case configs
    case interactions
    case engineSync

    var id: String { rawValue }

    var title: String {
        switch self {
        case .memories: String(localized: "Memories")
        case .configs: String(localized: "Configs & Agents")
        case .interactions: String(localized: "Interactions")
        case .engineSync: String(localized: "Engine & Sync")
        }
    }

    var icon: String {
        switch self {
        case .memories: "brain.head.profile"
        case .configs: "slider.horizontal.2.rectangle.and.arrow.trianglehead.2.clockwise.rotate.90"
        case .interactions: "clock.arrow.trianglehead.counterclockwise.rotate.90"
        case .engineSync: "icloud.and.arrow.up"
        }
    }
}

/// Native, theme-adaptive Personal AI Vault hub inside Adeck Mac.
/// Consolidates long-term personal memory, cross-agent configurations, archived
/// interactions, local AdeckDaemon engine controls, and Adeck Cloud sync.
struct PersonalAIVaultView: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var vault = PersonalAIVaultService.shared
    @ObservedObject private var remote = RemoteAccessController.shared
    @ObservedObject private var cloudAccountRegistry = CloudAccountExtensionRegistry.shared
    @ObservedObject private var cloudSyncRegistry = CloudSyncExtensionRegistry.shared

    @State private var selectedTab: PersonalAIVaultTab = .memories
    @State private var searchText = ""
    @State private var searchFocusTrigger = 0
    @FocusState private var isSearchFocused: Bool

    // Memory filters & editors
    @State private var selectedMemoryLayer: VaultMemoryLayer? = nil
    @State private var showArchivedMemories = false
    @State private var editingMemory: VaultMemoryItem?
    @State private var isCreatingMemory = false
    @State private var deletingMemory: VaultMemoryItem?

    // Agents & Configs editors
    @State private var selectedConfigKind: VaultConfigKind? = nil
    @State private var editingAgent: VaultAgentProfile?
    @State private var isCreatingAgent = false
    @State private var deletingAgent: VaultAgentProfile?
    @State private var editingConfig: VaultConfigAsset?
    @State private var isCreatingConfig = false
    @State private var deletingConfig: VaultConfigAsset?
    @State private var showingLocalScanner = false
    @State private var discoveredAssets: [PersonalAIVaultService.DiscoveredLocalAsset] = []

    // Interactions selection
    @State private var selectedSessionID: String?
    @State private var starredOnly = false
    @State private var deletingSession: VaultInteractionSession?
    @State private var whitelistSearchQuery = ""

    private var cardFill: Color {
        colorScheme == .dark ? Color.white.opacity(0.045) : Color.black.opacity(0.024)
    }

    private var cardStroke: Color {
        colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.08)
    }

    private var elevatedSurface: Color {
        colorScheme == .dark ? Color.white.opacity(0.07) : Color(nsColor: .controlBackgroundColor)
    }

    private var trimmedSearch: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        VStack(spacing: 0) {
            vaultHeaderBar
            Divider()
            if let banner = vault.statusBanner {
                statusToastBar(banner, isError: false)
                Divider()
            } else if let err = vault.lastSyncError {
                statusToastBar(err, isError: true)
                Divider()
            }

            if !trimmedSearch.isEmpty {
                universalSearchResultsPane
            } else {
                switch selectedTab {
                case .memories:
                    memoriesWorkspace
                case .configs:
                    configsAndAgentsWorkspace
                case .interactions:
                    interactionsWorkspace
                case .engineSync:
                    engineAndSyncWorkspace
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            Task {
                await vault.refreshLocalDaemon()
                await vault.refreshCloudProjects(force: false)
                if vault.isCloudSignedIn && vault.autoSyncEnabled {
                    await vault.syncWithCloud()
                }
            }
        }
        .sheet(item: $editingMemory) { draft in
            VaultMemoryEditorSheet(
                initialItem: draft,
                isNew: isCreatingMemory,
                onSave: { saved in
                    vault.upsertMemory(saved)
                    editingMemory = nil
                },
                onCancel: { editingMemory = nil }
            )
        }
        .sheet(item: $editingAgent) { draft in
            VaultAgentEditorSheet(
                initialProfile: draft,
                isNew: isCreatingAgent,
                onSave: { saved in
                    vault.upsertAgent(saved)
                    editingAgent = nil
                },
                onCancel: { editingAgent = nil }
            )
        }
        .sheet(item: $editingConfig) { draft in
            VaultConfigEditorSheet(
                initialAsset: draft,
                isNew: isCreatingConfig,
                onSave: { saved in
                    vault.upsertConfig(saved)
                    editingConfig = nil
                },
                onCancel: { editingConfig = nil }
            )
        }
        .sheet(isPresented: $showingLocalScanner) {
            VaultLocalAssetScannerSheet(
                assets: discoveredAssets,
                onImport: { item in
                    vault.importDiscoveredAsset(item)
                },
                onClose: { showingLocalScanner = false }
            )
        }
        .alert(
            String(localized: "Delete Memory?"),
            isPresented: Binding(get: { deletingMemory != nil }, set: { if !$0 { deletingMemory = nil } }),
            presenting: deletingMemory
        ) { item in
            Button(String(localized: "Delete"), role: .destructive) {
                vault.deleteMemory(id: item.id)
                deletingMemory = nil
            }
            Button(String(localized: "Cancel"), role: .cancel) { deletingMemory = nil }
        } message: { item in
            Text(item.summary)
        }
        .alert(
            String(localized: "Delete Agent Profile?"),
            isPresented: Binding(get: { deletingAgent != nil }, set: { if !$0 { deletingAgent = nil } }),
            presenting: deletingAgent
        ) { item in
            Button(String(localized: "Delete"), role: .destructive) {
                vault.deleteAgent(id: item.id)
                deletingAgent = nil
            }
            Button(String(localized: "Cancel"), role: .cancel) { deletingAgent = nil }
        } message: { item in
            Text(item.title)
        }
        .alert(
            String(localized: "Delete Config Asset?"),
            isPresented: Binding(get: { deletingConfig != nil }, set: { if !$0 { deletingConfig = nil } }),
            presenting: deletingConfig
        ) { item in
            Button(String(localized: "Delete"), role: .destructive) {
                vault.deleteConfig(id: item.id)
                deletingConfig = nil
            }
            Button(String(localized: "Cancel"), role: .cancel) { deletingConfig = nil }
        } message: { item in
            Text(item.title)
        }
        .alert(
            String(localized: "Delete Archived Session?"),
            isPresented: Binding(get: { deletingSession != nil }, set: { if !$0 { deletingSession = nil } }),
            presenting: deletingSession
        ) { item in
            Button(String(localized: "Delete"), role: .destructive) {
                vault.deleteSession(id: item.id)
                if selectedSessionID == item.id { selectedSessionID = nil }
                deletingSession = nil
            }
            Button(String(localized: "Cancel"), role: .cancel) { deletingSession = nil }
        } message: { item in
            Text(item.title)
        }
    }

    // MARK: - Top Header Bar

    private var vaultHeaderBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 7) {
                        Image(systemName: "sparkles.rectangle.stack.fill")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(AdeckHighlight.foreground)
                        Text(String(localized: "Adeck Cloud"))
                            .font(.system(size: 15, weight: .semibold))
                        syncStatusPill
                    }
                    Text(String(localized: "Your memories, rules, agent profiles, and cross-device interactions synced in Adeck Cloud."))
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                // Universal Search Field
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    TextField(String(localized: "Search memories, configs, sessions…"), text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .focused($isSearchFocused)
                        .autoFocusOnAppear($isSearchFocused, trigger: searchFocusTrigger)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help(String(localized: "Clear search"))
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5.5)
                .frame(width: 240)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(elevatedSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(cardStroke, lineWidth: 1)
                )

                Button {
                    Task {
                        await vault.refreshLocalDaemon()
                        await vault.syncWithCloud()
                    }
                } label: {
                    HStack(spacing: 5) {
                        if vault.isSyncing {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        Text(String(localized: "Sync Now"))
                            .font(.system(size: 12, weight: .medium))
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(vault.isSyncing)
                .help(String(localized: "Sync with Adeck Cloud"))
            }

            // 4-tab navigation strip + quick KPI counters
            HStack(spacing: 6) {
                ForEach(PersonalAIVaultTab.allCases) { tab in
                    let selected = selectedTab == tab && trimmedSearch.isEmpty
                    let badge: Int? = {
                        switch tab {
                        case .memories:
                            return vault.proposedMemories.isEmpty ? nil : vault.proposedMemories.count
                        case .configs:
                            return vault.activeConfigs.isEmpty ? nil : vault.activeConfigs.count
                        case .interactions:
                            return vault.activeSessions.isEmpty ? nil : vault.activeSessions.count
                        case .engineSync:
                            return nil
                        }
                    }()
                    Button {
                        searchText = ""
                        selectedTab = tab
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 11.5, weight: .medium))
                            Text(tab.title)
                                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                            if let badge {
                                Text("\(badge)")
                                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(
                                        Capsule().fill(
                                            tab == .memories && !vault.proposedMemories.isEmpty
                                                ? Color.orange.opacity(0.22)
                                                : Color.secondary.opacity(0.16)
                                        )
                                    )
                                    .foregroundStyle(
                                        tab == .memories && !vault.proposedMemories.isEmpty ? .orange : .secondary
                                    )
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5.5)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(selected ? AdeckHighlight.softFill(for: colorScheme) : Color.clear)
                        )
                        .foregroundStyle(selected ? AdeckHighlight.foreground(for: colorScheme) : .primary)
                    }
                    .buttonStyle(.plain)
                }

                Spacer()

                HStack(spacing: 10) {
                    statChip(icon: "brain", value: "\(vault.activeMemories.filter { $0.status == .active }.count)", tint: AdeckHighlight.foreground)
                    statChip(icon: "person.2", value: "\(vault.activeAgents.count)", tint: .green)
                    statChip(icon: "desktopcomputer", value: "\(max(1, vault.syncedDevices.count))", tint: AdeckHighlight.accent)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var syncStatusPill: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(syncPillColor)
                .frame(width: 6.5, height: 6.5)
            Text(syncPillText)
        }
        .font(.system(size: 10.5, weight: .medium))
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(Capsule().fill(cardFill))
        .overlay(Capsule().stroke(cardStroke, lineWidth: 1))
        .foregroundStyle(.secondary)
    }

    private var syncPillColor: Color {
        switch vault.effectiveSyncPhase {
        case .syncing: AdeckHighlight.foreground
        case .synced: .green
        case .error: .orange
        case .idle: vault.isCloudSignedIn ? AdeckHighlight.accent : .secondary
        case .unconfigured: .secondary
        }
    }

    private var syncPillText: String {
        switch vault.effectiveSyncPhase {
        case .syncing:
            if let p = vault.effectiveSyncProgress, p.totalSessions > 0 {
                return String(
                    format: String(localized: "Syncing %d/%d…"),
                    p.completedSessions,
                    p.totalSessions
                )
            }
            return String(localized: "Syncing…")
        case .error:
            return String(localized: "Sync Error")
        case .synced:
            if let ts = vault.effectiveLastSyncedAt {
                let rel = VaultDateCodec.relativeLabel(for: ts)
                if !rel.isEmpty {
                    return String(localized: "Cloud · \(rel)")
                }
            }
            return String(localized: "Cloud Connected")
        case .idle:
            return vault.isCloudSignedIn ? String(localized: "Cloud Connected") : String(localized: "Local Only")
        case .unconfigured:
            return String(localized: "Local Only")
        }
    }

    private func statChip(icon: String, value: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10.5))
                .foregroundStyle(tint)
            Text(value)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(.secondary)
        }
    }

    private func statusToastBar(_ message: String, isError: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.system(size: 12))
                .foregroundStyle(isError ? .orange : .green)
            Text(message)
                .font(.system(size: 12))
                .lineLimit(2)
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 7)
        .background((isError ? Color.orange : Color.green).opacity(0.10))
    }

    // MARK: - 1. Memories Workspace

    private var filteredMemories: [VaultMemoryItem] {
        vault.activeMemories.filter { item in
            if item.status == .proposed { return false }
            if !showArchivedMemories && item.status == .archived { return false }
            if let layer = selectedMemoryLayer, item.layer != layer { return false }
            return true
        }
    }

    private var memoriesWorkspace: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                // Pending Review Inbox for proposed memories
                if !vault.proposedMemories.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "tray.full.fill")
                                .foregroundStyle(.orange)
                            Text(String(localized: "Pending Review (\(vault.proposedMemories.count))"))
                                .font(.system(size: 13, weight: .semibold))
                            Spacer()
                            Text(String(localized: "Approve memories before injecting into your Agents"))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }

                        ForEach(vault.proposedMemories) { item in
                            HStack(alignment: .top, spacing: 10) {
                                layerBadge(item.layer)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.summary)
                                        .font(.system(size: 12.5, weight: .semibold))
                                    Text(item.content)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(3)
                                }
                                Spacer()
                                HStack(spacing: 6) {
                                    Button(String(localized: "Approve")) {
                                        vault.approveMemory(id: item.id)
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .tint(AdeckHighlight.solidFill)
                                    .controlSize(.small)

                                    Button(String(localized: "Edit")) {
                                        isCreatingMemory = false
                                        editingMemory = item
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)

                                    Button(String(localized: "Dismiss")) {
                                        vault.deleteMemory(id: item.id)
                                    }
                                    .buttonStyle(.borderless)
                                    .foregroundStyle(.secondary)
                                    .controlSize(.small)
                                }
                            }
                            .padding(11)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.orange.opacity(0.08)))
                            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Color.orange.opacity(0.24), lineWidth: 1))
                        }
                    }
                }

                // Filter bar + Add Memory button
                HStack(spacing: 6) {
                    layerFilterPill(title: String(localized: "All"), isSelected: selectedMemoryLayer == nil) {
                        selectedMemoryLayer = nil
                    }
                    ForEach(VaultMemoryLayer.allCases) { layer in
                        layerFilterPill(title: layer.localizedTitle, isSelected: selectedMemoryLayer == layer) {
                            selectedMemoryLayer = layer
                        }
                    }
                    Spacer()
                    Toggle(String(localized: "Archived"), isOn: $showArchivedMemories)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)

                    Button {
                        isCreatingMemory = true
                        editingMemory = VaultMemoryItem(
                            layer: selectedMemoryLayer ?? .preference,
                            summary: "",
                            content: ""
                        )
                    } label: {
                        Label(String(localized: "New Memory"), systemImage: "plus")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(AdeckHighlight.solidFill)
                    .controlSize(.small)
                }

                if filteredMemories.isEmpty {
                    emptyStateCard(
                        icon: "brain.head.profile",
                        title: String(localized: "No Memories Yet"),
                        subtitle: String(localized: "Store your coding preferences, project context, and lessons learned. Every connected Agent will automatically remember them."),
                        actionTitle: String(localized: "Add First Memory")
                    ) {
                        isCreatingMemory = true
                        editingMemory = VaultMemoryItem(layer: .preference, summary: "", content: "")
                    }
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 12)], spacing: 12) {
                        ForEach(filteredMemories) { item in
                            memoryCard(item)
                        }
                    }
                }
            }
            .padding(18)
        }
    }

    private func memoryCard(_ item: VaultMemoryItem) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                layerBadge(item.layer)
                if item.pinned {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                }
                if let agentID = item.agentID, !agentID.isEmpty, item.scope == "agent" {
                    Text("@\(agentID)")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let src = item.sourceAgent, !src.isEmpty, src != "manual" {
                    AgentBrandIcon(source: src, size: 13)
                }
                Text(VaultDateCodec.relativeLabel(for: item.updatedAt))
                    .font(.system(size: 10.5))
                    .foregroundStyle(.tertiary)
            }

            Text(item.summary)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(2)

            Text(item.content)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(4)
                .textSelection(.enabled)

            if !item.tags.isEmpty {
                HStack(spacing: 5) {
                    ForEach(item.tags.prefix(4), id: \.self) { tag in
                        Text("#\(tag)")
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.secondary.opacity(0.12)))
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(cardFill))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .stroke(item.pinned ? Color.orange.opacity(0.35) : cardStroke, lineWidth: 1)
        )
        .onTapGesture(count: 2) {
            isCreatingMemory = false
            editingMemory = item
        }
        .contextMenu {
            Button(item.pinned ? String(localized: "Unpin") : String(localized: "Pin to Top")) {
                vault.togglePinMemory(id: item.id)
            }
            Button(String(localized: "Edit…")) {
                isCreatingMemory = false
                editingMemory = item
            }
            Divider()
            Button(String(localized: "Copy Content")) {
                copyToPasteboard("\(item.summary)\n\n\(item.content)")
            }
            if item.status != .archived {
                Button(String(localized: "Archive")) {
                    vault.archiveMemory(id: item.id)
                }
            } else {
                Button(String(localized: "Restore to Active")) {
                    vault.approveMemory(id: item.id)
                }
            }
            Divider()
            Button(String(localized: "Delete…"), role: .destructive) {
                deletingMemory = item
            }
        }
    }

    // MARK: - 2. Configs & Agents Workspace

    private var filteredConfigs: [VaultConfigAsset] {
        vault.activeConfigs.filter { item in
            if let kind = selectedConfigKind, item.kind != kind { return false }
            return true
        }
    }

    private var configsAndAgentsWorkspace: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Logical Agents section
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(localized: "Logical Agent Profiles"))
                                .font(.system(size: 13.5, weight: .semibold))
                            Text(String(localized: "Reusable personas synced across Adeck Mac, CLI, Feishu, WeChat, and Cron."))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            isCreatingAgent = true
                            editingAgent = VaultAgentProfile(name: "", title: "")
                        } label: {
                            Label(String(localized: "New Agent"), systemImage: "plus")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 270), spacing: 12)], spacing: 12) {
                        ForEach(vault.activeAgents) { agent in
                            agentProfileCard(agent)
                        }
                    }
                }

                Divider()

                // Portable AI Configs section
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(String(localized: "Portable AI Configurations"))
                                .font(.system(size: 13.5, weight: .semibold))
                            Text(String(localized: "Rules, skills, MCP definitions, SSH targets, and schedules — secrets are always redacted before cloud sync."))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            discoveredAssets = vault.scanLocalAIAssets()
                            showingLocalScanner = true
                        } label: {
                            Label(String(localized: "Scan Local AI Configs"), systemImage: "sparkle.magnifyingglass")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            isCreatingConfig = true
                            editingConfig = VaultConfigAsset(kind: selectedConfigKind ?? .rule, slug: "", title: "")
                        } label: {
                            Label(String(localized: "New Config"), systemImage: "plus")
                                .font(.system(size: 12, weight: .medium))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(AdeckHighlight.solidFill)
                        .controlSize(.small)
                    }

                    HStack(spacing: 6) {
                        layerFilterPill(title: String(localized: "All"), isSelected: selectedConfigKind == nil) {
                            selectedConfigKind = nil
                        }
                        ForEach(VaultConfigKind.allCases) { kind in
                            layerFilterPill(title: kind.localizedTitle, isSelected: selectedConfigKind == kind) {
                                selectedConfigKind = kind
                            }
                        }
                    }

                    if filteredConfigs.isEmpty {
                        emptyStateCard(
                            icon: "doc.badge.gearshape",
                            title: String(localized: "No Portable Configs Stored"),
                            subtitle: String(localized: "Scan your local CLAUDE.md, AGENTS.md, and Skills or add a reusable cross-agent rule."),
                            actionTitle: String(localized: "Scan Local AI Configs")
                        ) {
                            discoveredAssets = vault.scanLocalAIAssets()
                            showingLocalScanner = true
                        }
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 12)], spacing: 12) {
                            ForEach(filteredConfigs) { asset in
                                configAssetCard(asset)
                            }
                        }
                    }
                }
            }
            .padding(18)
        }
    }

    private func agentProfileCard(_ agent: VaultAgentProfile) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                AgentBrandIcon(source: agent.defaultExecutor ?? "adeck-daemon", size: 18)
                VStack(alignment: .leading, spacing: 1) {
                    Text(agent.title)
                        .font(.system(size: 13, weight: .semibold))
                    Text("@\(agent.name)")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Text(agent.defaultExecutor ?? "claude")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(AdeckHighlight.accent.opacity(0.14)))
                    .foregroundStyle(AdeckHighlight.foreground)
            }

            if !agent.description.isEmpty {
                Text(agent.description)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            HStack(spacing: 8) {
                if let target = agent.defaultTargetID, !target.isEmpty {
                    Label(target, systemImage: "server.rack")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                if let model = agent.defaultModel, !model.isEmpty {
                    Label(model, systemImage: "cpu")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(cardFill))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(cardStroke, lineWidth: 1))
        .onTapGesture(count: 2) {
            isCreatingAgent = false
            editingAgent = agent
        }
        .contextMenu {
            Button(String(localized: "Edit Profile…")) {
                isCreatingAgent = false
                editingAgent = agent
            }
            Button(String(localized: "Copy System Prompt")) {
                copyToPasteboard(agent.systemPrompt)
            }
            if agent.name != "assistant" {
                Divider()
                Button(String(localized: "Delete…"), role: .destructive) {
                    deletingAgent = agent
                }
            }
        }
    }

    private func configAssetCard(_ asset: VaultConfigAsset) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Label(asset.kind.localizedTitle, systemImage: asset.kind.icon)
                    .font(.system(size: 10.5, weight: .semibold))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(Capsule().fill(asset.kind.tintColor.opacity(0.15)))
                    .foregroundStyle(asset.kind.tintColor)

                Text(asset.slug)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)

                Spacer()

                if asset.secretRedacted {
                    Image(systemName: "lock.shield")
                        .font(.system(size: 11))
                        .foregroundStyle(.green)
                        .help(String(localized: "Secrets redacted before cloud sync"))
                }

                Toggle("", isOn: Binding(
                    get: { asset.enabled },
                    set: { _ in vault.toggleConfigEnabled(id: asset.id) }
                ))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
            }

            Text(asset.title)
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)

            Text(asset.description.isEmpty ? asset.primaryBodyText : asset.description)
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .lineLimit(3)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(cardFill))
        .overlay(RoundedRectangle(cornerRadius: 11, style: .continuous).stroke(cardStroke, lineWidth: 1))
        .onTapGesture(count: 2) {
            isCreatingConfig = false
            editingConfig = asset
        }
        .contextMenu {
            Button(String(localized: "Edit Config…")) {
                isCreatingConfig = false
                editingConfig = asset
            }
            Button(asset.enabled ? String(localized: "Disable") : String(localized: "Enable")) {
                vault.toggleConfigEnabled(id: asset.id)
            }
            Button(String(localized: "Copy Payload")) {
                copyToPasteboard(asset.primaryBodyText)
            }
            Divider()
            Button(String(localized: "Delete…"), role: .destructive) {
                deletingConfig = asset
            }
        }
    }

    // MARK: - 3. Cross-Agent Interactions Archive

    private var visibleSessions: [VaultInteractionSession] {
        vault.activeSessions.filter { !starredOnly || $0.starred }
    }

    private var selectedSession: VaultInteractionSession? {
        if let id = selectedSessionID, let match = visibleSessions.first(where: { $0.id == id }) {
            return match
        }
        return visibleSessions.first
    }

    private var interactionsWorkspace: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Toggle(String(localized: "Starred Only"), isOn: $starredOnly)
                    .toggleStyle(.checkbox)
                    .font(.system(size: 11.5))
                Spacer()
                Button {
                    vault.captureLocalAdeckDaemonSessions()
                } label: {
                    Label(String(localized: "Capture Local Sessions"), systemImage: "tray.and.arrow.down")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 9)

            Divider()

            if visibleSessions.isEmpty {
                emptyStateCard(
                    icon: "bubble.left.and.text.bubble.right",
                    title: String(localized: "No Archived Interactions Yet"),
                    subtitle: String(localized: "Capture local Bot conversations or sync across devices to build your searchable personal AI history."),
                    actionTitle: String(localized: "Capture Local Sessions")
                ) {
                    vault.captureLocalAdeckDaemonSessions()
                }
                .padding(24)
            } else {
                HSplitView {
                    List(visibleSessions, selection: $selectedSessionID) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                AgentBrandIcon(source: item.sourceAgent, size: 14)
                                Text(item.title.isEmpty ? item.id : item.title)
                                    .font(.system(size: 12.5, weight: .semibold))
                                    .lineLimit(1)
                                Spacer()
                                if item.starred {
                                    Image(systemName: "star.fill")
                                        .font(.system(size: 10))
                                        .foregroundStyle(.yellow)
                                }
                            }
                            HStack(spacing: 6) {
                                if !item.sourceDevice.isEmpty {
                                    Text("@\(item.sourceDevice)")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                if !item.workspaceDisplayName.isEmpty {
                                    Text("· \(item.workspaceDisplayName)")
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Text(VaultDateCodec.relativeLabel(for: item.updatedAt))
                                    .font(.system(size: 10))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.vertical, 3)
                        .tag(item.id)
                        .contextMenu {
                            Button(item.starred ? String(localized: "Unstar") : String(localized: "Star")) {
                                vault.toggleStarSession(id: item.id)
                            }
                            Button(String(localized: "Distill Memory")) {
                                vault.proposeMemoryFromSession(item)
                                selectedTab = .memories
                            }
                            Button(String(localized: "Copy Session ID")) {
                                copyToPasteboard(item.id)
                            }
                            Divider()
                            Button(String(localized: "Delete…"), role: .destructive) {
                                deletingSession = item
                            }
                        }
                    }
                    .listStyle(.sidebar)
                    .frame(minWidth: 260, idealWidth: 300, maxWidth: 360)
                    .onChange(of: selectedSessionID) { _, newID in
                        if let newID {
                            Task { await vault.fetchSessionDetailFromCloud(sessionID: newID) }
                        }
                    }

                    if let session = selectedSession {
                        interactionDetailPane(session)
                            .frame(minWidth: 380, maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
        }
    }

    private func interactionDetailPane(_ session: VaultInteractionSession) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                AgentBrandIcon(source: session.sourceAgent, size: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(session.title)
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    HStack(spacing: 8) {
                        Text(session.sourceAgent)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(AdeckHighlight.foreground)
                        if !session.sourceDevice.isEmpty {
                            Text("@\(session.sourceDevice)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        if !session.workspacePath.isEmpty {
                            Text(session.workspacePath)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                    }
                }
                Spacer()
                Button {
                    vault.toggleStarSession(id: session.id)
                } label: {
                    Image(systemName: session.starred ? "star.fill" : "star")
                        .foregroundStyle(session.starred ? .yellow : .secondary)
                }
                .buttonStyle(.borderless)
                .help(session.starred ? String(localized: "Unstar") : String(localized: "Star"))

                Button {
                    vault.proposeMemoryFromSession(session)
                    selectedTab = .memories
                } label: {
                    Label(String(localized: "Distill Memory"), systemImage: "sparkles")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .buttonStyle(.borderedProminent)
                .tint(AdeckHighlight.solidFill)
                .controlSize(.small)
            }
            .padding(14)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let messages = session.messages, !messages.isEmpty {
                        ForEach(messages) { msg in
                            VStack(alignment: .leading, spacing: 4) {
                                Text(msg.role.uppercased())
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(msg.role == "user" ? AdeckHighlight.foreground : .secondary)
                                WincInlineMarkdownView(
                                    markdown: msg.content,
                                    baseDirectory: session.workspacePath.isEmpty ? nil : session.workspacePath,
                                    isDark: colorScheme == .dark,
                                    fontSize: 12.5
                                )
                                .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(11)
                            .background(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(msg.role == "user" ? AdeckHighlight.accent.opacity(0.10) : cardFill)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .stroke(cardStroke, lineWidth: 1)
                            )
                            .contextMenu {
                                Button(String(localized: "Copy Message")) {
                                    copyToPasteboard(msg.content)
                                }
                            }
                        }
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(String(localized: "Summary"))
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Text(session.summary.isEmpty ? session.title : session.summary)
                                .font(.system(size: 12.5))
                                .textSelection(.enabled)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(cardFill))
                    }
                }
                .padding(14)
            }
        }
    }

    // MARK: - 4. Engine & Cloud Sync Workspace

    private var engineAndSyncWorkspace: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Cloud Vault Sync Card
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label(String(localized: "Adeck Cloud"), systemImage: "icloud.fill")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(AdeckHighlight.foreground)
                        Spacer()
                        if vault.isCloudSignedIn {
                            HStack(spacing: 8) {
                                Text(remote.username)
                                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(Capsule().fill(Color.green.opacity(0.15)))
                                    .foregroundStyle(.green)
                                if let consoleButton = cloudAccountRegistry.service.makeAccountConsoleButton(
                                    forServer: remote.currentServerURLString,
                                    compact: true,
                                    language: AdeckAppLanguage.loadAndMigrate().rawValue
                                ) {
                                    consoleButton
                                }
                            }
                        } else if let signInView = cloudAccountRegistry.service.makeCompactCloudSignInView(
                            context: remote.makeCloudLoginContext(),
                            includeOtherButton: true,
                            showNotSignedInPrefix: false
                        ) {
                            signInView
                        }
                    }
                    .task(id: vault.isCloudSignedIn) {
                        if !vault.isCloudSignedIn {
                            await remote.refreshServerCapabilities()
                        }
                    }

                    if !vault.isCloudSignedIn, let authError = remote.error, !authError.isEmpty {
                        Text(authError)
                            .font(.system(size: 11.5))
                            .foregroundStyle(.red)
                            .textSelection(.enabled)
                    }

                    HStack(spacing: 18) {
                        Toggle(String(localized: "Auto-sync changes to Adeck Cloud"), isOn: $vault.autoSyncEnabled)
                            .font(.system(size: 12))
                        Toggle(String(localized: "Redact secrets before upload"), isOn: $vault.redactSecrets)
                            .font(.system(size: 12))
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text(String(localized: "Cloud Upload Categories"))
                                .font(.system(size: 12, weight: .semibold))
                            Spacer()
                            Text(String(localized: "\(vault.uploadScope.enabledCount) of 4 selected"))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 8)], alignment: .leading, spacing: 6) {
                            Toggle(isOn: $vault.uploadScope.memories) {
                                Label(String(localized: "Personal Memories"), systemImage: "brain.head.profile")
                                    .font(.system(size: 12))
                            }
                            .toggleStyle(.checkbox)

                            Toggle(isOn: $vault.uploadScope.agents) {
                                Label(String(localized: "Agent Profiles"), systemImage: "person.2")
                                    .font(.system(size: 12))
                            }
                            .toggleStyle(.checkbox)

                            Toggle(isOn: $vault.uploadScope.configs) {
                                Label(String(localized: "Portable Configs"), systemImage: "slider.horizontal.3")
                                    .font(.system(size: 12))
                            }
                            .toggleStyle(.checkbox)

                            Toggle(isOn: $vault.uploadScope.sessions) {
                                Label(String(localized: "Interaction Archive"), systemImage: "bubble.left.and.bubble.right")
                                    .font(.system(size: 12))
                            }
                            .toggleStyle(.checkbox)
                        }
                        Text(String(localized: "Unchecked categories remain strictly local on this device and are never uploaded to the cloud."))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }

                    Divider()

                    if let whitelistView = cloudSyncRegistry.service.makeProjectWhitelistSection(
                        bridge: PersonalAIVaultCloudSyncBridge.shared.bridge,
                        searchQuery: $whitelistSearchQuery,
                        compact: false,
                        maxListHeight: 260
                    ) {
                        whitelistView
                    }

                    if !vault.syncedDevices.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(String(localized: "Synced Devices"))
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                            ForEach(vault.syncedDevices) { dev in
                                HStack(spacing: 8) {
                                    Image(systemName: dev.platform == "ios" ? "iphone" : (dev.platform == "macos" ? "laptopcomputer" : "server.rack"))
                                        .foregroundStyle(.secondary)
                                    Text(dev.deviceName)
                                        .font(.system(size: 12, weight: .medium))
                                    Text(dev.platform)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(.tertiary)
                                    Spacer()
                                    Text(String(localized: "rev \(dev.lastCursor) · \(VaultDateCodec.relativeLabel(for: dev.lastSyncedAt))"))
                                        .font(.system(size: 11))
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 3)
                            }
                        }
                    }

                    HStack(spacing: 8) {
                        Button {
                            exportBundleWithPanel()
                        } label: {
                            Label(String(localized: "Export Portable Backup…"), systemImage: "square.and.arrow.up")
                                .font(.system(size: 12))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            importBundleWithPanel()
                        } label: {
                            Label(String(localized: "Import Backup…"), systemImage: "square.and.arrow.down")
                                .font(.system(size: 12))
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(15)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(cardFill))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(cardStroke, lineWidth: 1))

                // Local Adeck Daemon Engine Card
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Label(String(localized: "Local Adeck Daemon Engine"), systemImage: "terminal.fill")
                            .font(.system(size: 13.5, weight: .semibold))
                        Spacer()
                        HStack(spacing: 5) {
                            Circle()
                                .fill(vault.daemonReachable ? Color.green : Color.secondary)
                                .frame(width: 7, height: 7)
                            Text(vault.daemonReachable ? String(localized: "Running") : String(localized: "Offline"))
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        Button {
                            Task { await vault.refreshLocalDaemon() }
                        } label: {
                            Image(systemName: "arrow.clockwise")
                        }
                        .buttonStyle(.borderless)
                        .help(String(localized: "Refresh local Adeck Daemon status"))
                    }

                    if let health = vault.daemonHealth {
                        HStack(spacing: 14) {
                            Text("v\(health.version ?? "0.1")")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                            if let clis = health.localCLIs, !clis.isEmpty {
                                Text(String(localized: "CLIs: \(clis.joined(separator: ", "))"))
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if vault.isCloudSignedIn {
                                Button {
                                    Task { await vault.linkCloudAccountToLocalDaemon() }
                                } label: {
                                    Label(
                                        vault.daemonCloudStatus?.configured == true
                                            ? String(localized: "Re-sync Local Engine")
                                            : String(localized: "Link Cloud Account to Engine"),
                                        systemImage: "link.icloud"
                                    )
                                    .font(.system(size: 11.5, weight: .medium))
                                }
                                .buttonStyle(.borderedProminent)
                                .tint(AdeckHighlight.solidFill)
                                .controlSize(.small)
                            }
                        }

                        if !vault.daemonTargets.isEmpty {
                            Divider()
                            Text(String(localized: "Execution Targets & SSH Inject 2.0"))
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                            ForEach(vault.daemonTargets) { target in
                                HStack(spacing: 8) {
                                    Image(systemName: target.kind == "local" ? "laptopcomputer" : "server.rack")
                                        .foregroundStyle(target.status == "connected" ? .green : .secondary)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(target.name)
                                            .font(.system(size: 12.5, weight: .semibold))
                                        Text("\(target.user.map { "\($0)@" } ?? "")\(target.host) · \(target.status)")
                                            .font(.system(size: 10.5, design: .monospaced))
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    HStack(spacing: 5) {
                                        Button(String(localized: "Probe")) {
                                            Task { await vault.performDaemonTargetAction(id: target.id, action: "probe") }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)

                                        if target.kind == "ssh" {
                                            Button(String(localized: "Connect")) {
                                                Task { await vault.performDaemonTargetAction(id: target.id, action: "connect") }
                                            }
                                            .buttonStyle(.bordered)
                                            .controlSize(.mini)
                                        }

                                        Button(String(localized: "Test Tunnel")) {
                                            Task { await vault.performDaemonTargetAction(id: target.id, action: "test-tunnel") }
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                    }
                                }
                                .padding(.vertical, 4)
                                .contextMenu {
                                    Button(String(localized: "Probe Target")) {
                                        Task { await vault.performDaemonTargetAction(id: target.id, action: "probe") }
                                    }
                                    Button(String(localized: "Inject Global Hooks")) {
                                        Task { await vault.performDaemonTargetAction(id: target.id, action: "inject", body: ["global": true]) }
                                    }
                                    Button(String(localized: "Uninject Hooks")) {
                                        Task { await vault.performDaemonTargetAction(id: target.id, action: "uninject") }
                                    }
                                    Button(String(localized: "Copy Host")) {
                                        copyToPasteboard("\(target.user.map { "\($0)@" } ?? "")\(target.host)")
                                    }
                                }
                            }
                        }
                    } else {
                        Text(String(localized: "Start `adeck-daemon serve` locally or install it via `adeck-daemon daemon` to manage SSH Inject targets and Bot channels from Adeck."))
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(15)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(cardFill))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(cardStroke, lineWidth: 1))
            }
            .padding(18)
        }
    }

    // MARK: - Universal Search Results Pane

    private var universalSearchResultsPane: some View {
        let res = vault.searchLocal(query: trimmedSearch)
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(String(localized: "Search Results for “\(trimmedSearch)”"))
                    .font(.system(size: 13.5, weight: .semibold))

                if res.memories.isEmpty && res.configs.isEmpty && res.sessions.isEmpty {
                    Text(String(localized: "No matching memories, configurations, or archived sessions found."))
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .padding(.top, 12)
                }

                if !res.memories.isEmpty {
                    Text(String(localized: "Memories (\(res.memories.count))"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 12)], spacing: 12) {
                        ForEach(res.memories) { item in memoryCard(item) }
                    }
                }

                if !res.configs.isEmpty {
                    Text(String(localized: "Configurations (\(res.configs.count))"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 12)], spacing: 12) {
                        ForEach(res.configs) { item in configAssetCard(item) }
                    }
                }

                if !res.sessions.isEmpty {
                    Text(String(localized: "Interactions (\(res.sessions.count))"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                    ForEach(res.sessions) { item in
                        Button {
                            selectedSessionID = item.id
                            searchText = ""
                            selectedTab = .interactions
                        } label: {
                            HStack(spacing: 8) {
                                AgentBrandIcon(source: item.sourceAgent, size: 15)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title)
                                        .font(.system(size: 12.5, weight: .semibold))
                                    Text(item.summary)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                                Text(VaultDateCodec.relativeLabel(for: item.updatedAt))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(cardFill))
                            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(cardStroke, lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(18)
        }
    }

    // MARK: - Shared Helpers

    private func layerBadge(_ layer: VaultMemoryLayer) -> some View {
        Label(layer.localizedTitle, systemImage: layer.icon)
            .font(.system(size: 10.5, weight: .semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(layer.tintColor.opacity(0.15)))
            .foregroundStyle(layer.tintColor)
    }

    private func layerFilterPill(title: String, isSelected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(
                    Capsule().fill(isSelected ? AdeckHighlight.softFill(for: colorScheme) : cardFill)
                )
                .overlay(
                    Capsule().stroke(isSelected ? AdeckHighlight.softBorder(for: colorScheme) : cardStroke, lineWidth: 1)
                )
                .foregroundStyle(isSelected ? AdeckHighlight.foreground(for: colorScheme) : .primary)
        }
        .buttonStyle(.plain)
    }

    private func emptyStateCard(
        icon: String,
        title: String,
        subtitle: String,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(AdeckHighlight.foreground.opacity(0.85))
            Text(title)
                .font(.system(size: 14, weight: .semibold))
            Text(subtitle)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            Button(actionTitle, action: action)
                .buttonStyle(.borderedProminent)
                .tint(AdeckHighlight.solidFill)
                .controlSize(.small)
                .padding(.top, 4)
        }
        .padding(32)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(cardFill))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(cardStroke, lineWidth: 1))
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        vault.flashBanner(String(localized: "Copied to clipboard."))
    }

    private func exportBundleWithPanel() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "adeck-cloud-backup.json"
        if panel.runModal() == .OK, let url = panel.url {
            do {
                let data = try vault.exportPortableBundleData()
                try data.write(to: url, options: .atomic)
                vault.flashBanner(String(localized: "Exported Adeck Cloud backup."))
            } catch {
                vault.flashBanner(error.localizedDescription)
            }
        }
    }

    private func importBundleWithPanel() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url {
            do {
                let data = try Data(contentsOf: url)
                _ = try vault.importPortableBundleData(data)
            } catch {
                vault.flashBanner(error.localizedDescription)
            }
        }
    }
}

// MARK: - Editor Sheets

private struct VaultMemoryEditorSheet: View {
    @State private var draft: VaultMemoryItem
    @State private var tagsDraft: String
    let isNew: Bool
    let onSave: (VaultMemoryItem) -> Void
    let onCancel: () -> Void
    @FocusState private var summaryFocused: Bool

    init(
        initialItem: VaultMemoryItem,
        isNew: Bool,
        onSave: @escaping (VaultMemoryItem) -> Void,
        onCancel: @escaping () -> Void
    ) {
        _draft = State(initialValue: initialItem)
        _tagsDraft = State(initialValue: initialItem.tags.joined(separator: ", "))
        self.isNew = isNew
        self.onSave = onSave
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? String(localized: "New Personal Memory") : String(localized: "Edit Memory"))
                .font(.headline)

            Form {
                Picker(String(localized: "Layer"), selection: $draft.layer) {
                    ForEach(VaultMemoryLayer.allCases) { layer in
                        Text(layer.localizedTitle).tag(layer)
                    }
                }
                Picker(String(localized: "Status"), selection: $draft.status) {
                    ForEach(VaultMemoryStatus.allCases) { st in
                        Text(st.localizedTitle).tag(st)
                    }
                }
                Toggle(String(localized: "Pin to Top"), isOn: $draft.pinned)
                TextField(String(localized: "Summary"), text: $draft.summary)
                    .focused($summaryFocused)
                    .autoFocusOnAppear($summaryFocused)
                TextField(String(localized: "Tags (comma-separated)"), text: $tagsDraft)
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "Details"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextEditor(text: $draft.content)
                        .font(.system(size: 12.5))
                        .frame(minHeight: 110)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button(String(localized: "Cancel"), action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Save")) {
                    var final = draft
                    final.tags = tagsDraft
                        .split(separator: ",")
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    if final.content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        final.content = final.summary
                    }
                    onSave(final)
                }
                .buttonStyle(.borderedProminent)
                .tint(AdeckHighlight.solidFill)
                .disabled(draft.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(18)
        .frame(width: 480)
    }
}

private struct VaultAgentEditorSheet: View {
    @State private var draft: VaultAgentProfile
    let isNew: Bool
    let onSave: (VaultAgentProfile) -> Void
    let onCancel: () -> Void
    @FocusState private var nameFocused: Bool

    init(
        initialProfile: VaultAgentProfile,
        isNew: Bool,
        onSave: @escaping (VaultAgentProfile) -> Void,
        onCancel: @escaping () -> Void
    ) {
        _draft = State(initialValue: initialProfile)
        self.isNew = isNew
        self.onSave = onSave
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? String(localized: "New Agent Profile") : String(localized: "Edit Agent Profile"))
                .font(.headline)

            Form {
                TextField(String(localized: "Slug Name (e.g. reviewer)"), text: $draft.name)
                    .focused($nameFocused)
                    .autoFocusOnAppear($nameFocused)
                    .disabled(!isNew && draft.name == "assistant")
                TextField(String(localized: "Display Title"), text: $draft.title)
                TextField(String(localized: "Description"), text: $draft.description)
                TextField(String(localized: "Style / Soul"), text: $draft.soul)
                TextField(
                    String(localized: "Default CLI (claude / codex / gemini)"),
                    text: Binding(
                        get: { draft.defaultExecutor ?? "claude" },
                        set: { draft.defaultExecutor = $0 }
                    )
                )
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "System Prompt"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextEditor(text: $draft.systemPrompt)
                        .font(.system(size: 12.5))
                        .frame(minHeight: 100)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button(String(localized: "Cancel"), action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Save")) {
                    var final = draft
                    if final.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        final.title = final.name
                    }
                    onSave(final)
                }
                .buttonStyle(.borderedProminent)
                .tint(AdeckHighlight.solidFill)
                .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(18)
        .frame(width: 500)
    }
}

private struct VaultConfigEditorSheet: View {
    @State private var draft: VaultConfigAsset
    @State private var bodyText: String
    let isNew: Bool
    let onSave: (VaultConfigAsset) -> Void
    let onCancel: () -> Void
    @FocusState private var titleFocused: Bool

    init(
        initialAsset: VaultConfigAsset,
        isNew: Bool,
        onSave: @escaping (VaultConfigAsset) -> Void,
        onCancel: @escaping () -> Void
    ) {
        _draft = State(initialValue: initialAsset)
        _bodyText = State(initialValue: initialAsset.primaryBodyText == "{}" ? "" : initialAsset.primaryBodyText)
        self.isNew = isNew
        self.onSave = onSave
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? String(localized: "New Portable Config") : String(localized: "Edit Portable Config"))
                .font(.headline)

            Form {
                Picker(String(localized: "Kind"), selection: $draft.kind) {
                    ForEach(VaultConfigKind.allCases) { kind in
                        Text(kind.localizedTitle).tag(kind)
                    }
                }
                TextField(String(localized: "Title"), text: $draft.title)
                    .focused($titleFocused)
                    .autoFocusOnAppear($titleFocused)
                TextField(String(localized: "Slug"), text: $draft.slug)
                TextField(String(localized: "Description"), text: $draft.description)
                VStack(alignment: .leading, spacing: 4) {
                    Text(String(localized: "Rule Markdown or JSON Content"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextEditor(text: $bodyText)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(minHeight: 130)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button(String(localized: "Cancel"), action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(String(localized: "Save")) {
                    var final = draft
                    let cleanedSlug = final.slug.trimmingCharacters(in: .whitespacesAndNewlines)
                    if cleanedSlug.isEmpty {
                        final.slug = final.title.lowercased().replacingOccurrences(of: " ", with: "-")
                    }
                    if let data = bodyText.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                        final.payload = obj.mapValues(VaultJSONValue.fromFoundation)
                    } else {
                        final.payload = ["markdown": .string(bodyText)]
                    }
                    onSave(final)
                }
                .buttonStyle(.borderedProminent)
                .tint(AdeckHighlight.solidFill)
                .disabled(draft.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.return, modifiers: .command)
            }
        }
        .padding(18)
        .frame(width: 520)
    }
}

private struct VaultLocalAssetScannerSheet: View {
    let assets: [PersonalAIVaultService.DiscoveredLocalAsset]
    let onImport: (PersonalAIVaultService.DiscoveredLocalAsset) -> Void
    let onClose: () -> Void
    @State private var importedIDs: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Discovered Local AI Configurations"))
                        .font(.headline)
                    Text(String(localized: "Capture your existing Claude, Codex, Gemini rules and installed Skills into Adeck Cloud."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if assets.isEmpty {
                Text(String(localized: "No local CLAUDE.md, AGENTS.md, or ~/.agents/skills entries found on this Mac."))
                    .font(.system(size: 12.5))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 24)
            } else {
                List(assets) { item in
                    HStack(spacing: 10) {
                        Image(systemName: item.kind.icon)
                            .foregroundStyle(item.kind.tintColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.system(size: 12.5, weight: .semibold))
                            Text(item.sourcePath)
                                .font(.system(size: 10.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if importedIDs.contains(item.id) {
                            Label(String(localized: "Captured"), systemImage: "checkmark.circle.fill")
                                .font(.system(size: 11.5))
                                .foregroundStyle(.green)
                        } else {
                            Button(String(localized: "Capture")) {
                                onImport(item)
                                importedIDs.insert(item.id)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(.vertical, 2)
                }
                .frame(minHeight: 240, maxHeight: 340)
            }

            HStack {
                Spacer()
                Button(String(localized: "Done"), action: onClose)
                    .buttonStyle(.borderedProminent)
                    .tint(AdeckHighlight.solidFill)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 560)
    }
}

#endif
