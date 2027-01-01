import SwiftUI
import UIKit

/// A discoverable on-disk historical session returned by the remote host's
/// `agents.sessions` RPC, paired with the Agent CLI and workspace it belongs to.
struct RemoteHistoricalSessionItem: Identifiable, Equatable, Sendable {
    let agentID: String
    let agentDisplayName: String
    let cwd: String
    let session: RemoteAgentSession

    var id: String { "\(agentID)::\(session.id)" }

    var displayTitle: String {
        let trimmed = session.title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? session.id : trimmed
    }

    var shortSessionID: String {
        let trimmed = session.id.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 12 { return trimmed }
        return String(trimmed.prefix(8)) + "…"
    }

    static func sortNewestFirst(_ items: [Self]) -> [Self] {
        items.sorted { lhs, rhs in
            if lhs.session.last_modified != rhs.session.last_modified {
                return lhs.session.last_modified > rhs.session.last_modified
            }
            return lhs.id < rhs.id
        }
    }
}

/// Interactive sheet for browsing, searching, and resuming historical CLI Agent
/// sessions stored on the connected remote host.
struct RemoteHistoryResumeSheet: View {
    @ObservedObject var store: MobileStore
    @ObservedObject private var observer: MobileAgentObserver

    let deviceID: String
    let initialCwd: String?
    let initialAgentID: String?
    let onLaunchStarted: () -> Void
    let onLaunchFailed: () -> Void
    let onResumed: () -> Void
    var onSelectForCompose: ((RemoteHistoricalSessionItem) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss
    @State private var selectedCwd: String
    @State private var selectedAgentID: String?
    @State private var executionMode: String = "default"
    @State private var reasoningEffort: CodexMobileEffortOption?
    @State private var items: [RemoteHistoricalSessionItem] = []
    @State private var isLoading = false
    @State private var loadError: String?
    @State private var resumingItemID: String?
    @State private var resumeError: String?
    @State private var searchQuery = ""
    @State private var showingDirectoryBrowser = false
    @State private var reloadToken = 0

    init(
        store: MobileStore,
        deviceID: String,
        initialCwd: String? = nil,
        initialAgentID: String? = nil,
        onLaunchStarted: @escaping () -> Void,
        onLaunchFailed: @escaping () -> Void,
        onResumed: @escaping () -> Void,
        onSelectForCompose: ((RemoteHistoricalSessionItem) -> Void)? = nil
    ) {
        self.store = store
        self.observer = store.agents
        self.deviceID = deviceID
        self.initialCwd = initialCwd
        self.initialAgentID = initialAgentID
        self.onLaunchStarted = onLaunchStarted
        self.onLaunchFailed = onLaunchFailed
        self.onResumed = onResumed
        self.onSelectForCompose = onSelectForCompose
        _selectedCwd = State(initialValue: initialCwd ?? "")
        _selectedAgentID = State(initialValue: initialAgentID)
    }

    private var catalog: RemoteAgentCatalog {
        observer.catalogs[deviceID] ?? .empty
    }

    private var resumableAgents: [RemoteAgentCatalogAgent] {
        catalog.agents.filter { RemoteAgent.supportsSessionResume(agentID: $0.id) }
    }

    private var candidateWorkspaces: [String] {
        var seen = Set<String>()
        var result: [String] = []
        func add(_ raw: String?) {
            guard var path = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !path.isEmpty,
                  !RemoteAgent.isBotManagedPath(path) else {
                return
            }
            while path.count > 1 && path.hasSuffix("/") {
                path.removeLast()
            }
            if seen.insert(path).inserted {
                result.append(path)
            }
        }
        add(initialCwd)
        for project in catalog.common_project_directories { add(project.path) }
        for path in catalog.workspaces { add(path) }
        for agent in observer.agents where agent.device_id == deviceID { add(agent.cwd) }
        for saved in observer.savedSessions where saved.deviceID == deviceID { add(saved.agent.cwd) }
        return result
    }

    private var selectedWorkspaceName: String {
        guard !selectedCwd.isEmpty else { return String(localized: "Select Project") }
        let last = URL(fileURLWithPath: selectedCwd).lastPathComponent
        return last.isEmpty ? selectedCwd : last
    }

    private var availableEffortOptions: [CodexMobileEffortOption] {
        guard let selectedAgentID else { return [] }
        return CodexMobileAgentCapabilities.launchEffortOptions(
            for: selectedAgentID,
            modelID: nil
        )
    }

    private var filteredItems: [RemoteHistoricalSessionItem] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return items }
        return items.filter { item in
            item.displayTitle.localizedCaseInsensitiveContains(query)
                || item.session.id.localizedCaseInsensitiveContains(query)
                || item.agentDisplayName.localizedCaseInsensitiveContains(query)
        }
    }

    private var queryKey: String {
        [
            deviceID,
            selectedCwd,
            selectedAgentID ?? "__all__",
            resumableAgents.map(\.id).joined(separator: ","),
            String(reloadToken),
        ].joined(separator: "|")
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                filterBar
                Rectangle().fill(Theme.hairline).frame(height: 1)

                if let resumeError {
                    ErrorBannerView(message: resumeError, onDismiss: { self.resumeError = nil })
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                }

                contentBody
            }
            .background(Theme.bg.ignoresSafeArea())
            .navigationTitle(Text("Resume Historical Session"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchQuery, prompt: Text("Search historical sessions…"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Close")) { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        reloadToken += 1
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(isLoading || selectedCwd.isEmpty)
                    .accessibilityLabel(Text("Refresh"))
                }
            }
            .sheet(isPresented: $showingDirectoryBrowser) {
                NavigationStack {
                    AgentDirectoryBrowserView(store: store, deviceID: deviceID) { path in
                        selectedCwd = path
                    }
                }
            }
            .onAppear {
                ensureDefaultWorkspace()
            }
            .onChange(of: selectedAgentID) { _, _ in
                if let eff = reasoningEffort, !availableEffortOptions.contains(eff) {
                    reasoningEffort = nil
                }
            }
            .task(id: queryKey) {
                ensureDefaultWorkspace()
                await loadSessions()
            }
        }
    }

    // MARK: - Filter Bar

    private var filterBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    workspacePickerMenu
                    modePickerMenu
                    if !availableEffortOptions.isEmpty {
                        effortPickerMenu
                    }
                }
                .padding(.horizontal, 16)
            }

            if resumableAgents.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        agentFilterPill(id: nil, title: String(localized: "All Agents"))
                        ForEach(resumableAgents) { agent in
                            agentFilterPill(id: agent.id, title: agent.display_name)
                        }
                    }
                    .padding(.horizontal, 16)
                }
            }
        }
        .padding(.vertical, 10)
        .background(Theme.bg)
    }

    private var workspacePickerMenu: some View {
        Menu {
            if !candidateWorkspaces.isEmpty {
                Section(String(localized: "Projects")) {
                    ForEach(candidateWorkspaces.prefix(10), id: \.self) { path in
                        Button {
                            selectedCwd = path
                        } label: {
                            let label = URL(fileURLWithPath: path).lastPathComponent
                            let display = label.isEmpty ? path : label
                            if selectedCwd == path {
                                Label(display, systemImage: "checkmark")
                            } else {
                                Text(display)
                            }
                        }
                    }
                }
            }
            Divider()
            Button {
                showingDirectoryBrowser = true
            } label: {
                Label("Browse…", systemImage: "folder")
            }
        } label: {
            CodexComposerChipLabel(
                icon: "folder",
                text: selectedWorkspaceName,
                showChevron: true
            )
        }
    }

    private var modePickerMenu: some View {
        let modeTitle: String = switch executionMode {
        case "plan": String(localized: "Plan")
        case "chat": String(localized: "Chat")
        default: String(localized: "Auto")
        }
        return Menu {
            Button { executionMode = "default" } label: {
                executionMode == "default"
                    ? Label("Autonomous", systemImage: "checkmark")
                    : Label("Autonomous", systemImage: "bolt")
            }
            Button { executionMode = "plan" } label: {
                executionMode == "plan"
                    ? Label("Plan first", systemImage: "checkmark")
                    : Label("Plan first", systemImage: "list.bullet.clipboard")
            }
            Button { executionMode = "chat" } label: {
                executionMode == "chat"
                    ? Label("Chat only", systemImage: "checkmark")
                    : Label("Chat only", systemImage: "bubble.left")
            }
        } label: {
            CodexComposerChipLabel(
                icon: "slider.horizontal.3",
                text: modeTitle,
                showChevron: true
            )
        }
    }

    private var effortPickerMenu: some View {
        Menu {
            Button {
                reasoningEffort = nil
            } label: {
                if reasoningEffort == nil {
                    Label("CLI default", systemImage: "checkmark")
                } else {
                    Text("CLI default")
                }
            }
            ForEach(availableEffortOptions) { effort in
                Button {
                    reasoningEffort = effort
                } label: {
                    if reasoningEffort == effort {
                        Label(effort.localizedTitle, systemImage: "checkmark")
                    } else {
                        Text(effort.localizedTitle)
                    }
                }
            }
        } label: {
            CodexComposerChipLabel(
                icon: "bolt",
                text: reasoningEffort?.localizedTitle ?? String(localized: "Thinking Depth"),
                showChevron: true,
                tint: reasoningEffort != nil ? Theme.accent : nil
            )
        }
    }

    private func agentFilterPill(id: String?, title: String) -> some View {
        let isSelected = selectedAgentID == id
        return Button {
            selectedAgentID = id
            MobileHaptics.selection()
        } label: {
            Text(title)
                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(isSelected ? .white : Theme.textSecondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    isSelected ? Theme.accent : Theme.surfaceRaised.opacity(0.85),
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Content

    @ViewBuilder
    private var contentBody: some View {
        if selectedCwd.isEmpty {
            VStack(spacing: 14) {
                ContentUnavailableView(
                    "Choose a project folder",
                    systemImage: "folder",
                    description: Text("Select a workspace on the remote host to inspect its historical sessions.")
                )
                Button {
                    showingDirectoryBrowser = true
                } label: {
                    Label("Browse…", systemImage: "folder")
                }
                .buttonStyle(PrimaryButtonStyle())
                .frame(maxWidth: 220)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if resumableAgents.isEmpty {
            ContentUnavailableView(
                "No resumable Agents detected",
                systemImage: "clock.arrow.circlepath",
                description: Text("Install a supported CLI Agent on the remote host to resume historical sessions.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isLoading && items.isEmpty {
            VStack(spacing: 10) {
                ProgressView()
                    .tint(Theme.textSecondary)
                Text("Loading historical sessions…")
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(Theme.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let loadError, items.isEmpty {
            VStack(spacing: 12) {
                ContentUnavailableView(
                    "Unable to load historical sessions",
                    systemImage: "exclamationmark.triangle",
                    description: Text(loadError)
                )
                Button {
                    reloadToken += 1
                } label: {
                    Text("Retry")
                }
                .buttonStyle(PrimaryButtonStyle())
                .frame(maxWidth: 180)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredItems.isEmpty {
            if searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                ContentUnavailableView(
                    "No historical sessions found",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("Previous closed sessions for this project will appear here.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView.search(text: searchQuery)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else {
            List {
                if !selectedCwd.isEmpty {
                    Section {
                        ForEach(filteredItems) { item in
                            sessionRow(item)
                                .listRowBackground(Theme.surface)
                        }
                    } header: {
                        Text(selectedCwd)
                            .font(.system(size: 11, design: .monospaced))
                            .textCase(nil)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .refreshable {
                await loadSessions()
            }
        }
    }

    private func sessionRow(_ item: RemoteHistoricalSessionItem) -> some View {
        let isResuming = resumingItemID == item.id
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: item.displayTitle)
                    .font(.system(size: 14.5, weight: .medium))
                    .foregroundStyle(Theme.textPrimary)
                    .lineLimit(2)

                HStack(spacing: 5) {
                    Text(item.agentDisplayName)
                        .fontWeight(.medium)
                        .foregroundStyle(Theme.textSecondary)
                    if let relative = Self.relativeTimeString(from: item.session.last_modified) {
                        Text("·")
                        Text(relative)
                    }
                    Text("·")
                    Text(verbatim: item.shortSessionID)
                        .font(.system(size: 10.5, design: .monospaced))
                }
                .font(.system(size: 11.5))
                .foregroundStyle(Theme.textTertiary)
                .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button {
                Task { await resume(item) }
            } label: {
                Group {
                    if isResuming {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white)
                            .frame(minWidth: 54)
                    } else {
                        Label("Resume", systemImage: "play.fill")
                            .font(.system(size: 12, weight: .semibold))
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
                .background(Theme.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(resumingItemID != nil)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .contextMenu {
            Button {
                Task { await resume(item) }
            } label: {
                Label("Resume Now", systemImage: "play.fill")
            }
            if let onSelectForCompose {
                Button {
                    onSelectForCompose(item)
                    dismiss()
                } label: {
                    Label("Resume with Prompt…", systemImage: "text.bubble")
                }
            }
            Button {
                UIPasteboard.general.string = item.session.id
                MobileHaptics.light()
            } label: {
                Label("Copy Session ID", systemImage: "doc.on.doc")
            }
        }
    }

    // MARK: - Loading & Resuming

    private func ensureDefaultWorkspace() {
        if selectedCwd.isEmpty, let first = candidateWorkspaces.first {
            selectedCwd = first
        }
        if let selectedAgentID,
           !resumableAgents.contains(where: { $0.id == selectedAgentID }) {
            self.selectedAgentID = nil
        }
    }

    private func loadSessions() async {
        guard !selectedCwd.isEmpty else {
            items = []
            loadError = nil
            return
        }
        let targets: [RemoteAgentCatalogAgent]
        if let selectedAgentID,
           let matched = resumableAgents.first(where: { $0.id == selectedAgentID }) {
            targets = [matched]
        } else {
            targets = resumableAgents
        }
        guard !targets.isEmpty else {
            items = []
            loadError = nil
            return
        }

        enum BatchOutcome {
            case success([RemoteHistoricalSessionItem])
            case failure(String)
        }

        let targetCwd = selectedCwd
        let targetDevice = deviceID
        let agentObserver = observer
        isLoading = true
        loadError = nil
        defer { isLoading = false }

        let tasks: [Task<BatchOutcome, Never>] = targets.map { agent in
            let agentID = agent.id
            let displayName = agent.display_name
            return Task { @MainActor in
                do {
                    let list = try await agentObserver.sessions(
                        deviceID: targetDevice,
                        agentID: agentID,
                        cwd: targetCwd
                    )
                    let mapped = list.map { session in
                        RemoteHistoricalSessionItem(
                            agentID: agentID,
                            agentDisplayName: displayName,
                            cwd: targetCwd,
                            session: session
                        )
                    }
                    return .success(mapped)
                } catch {
                    return .failure(error.localizedDescription)
                }
            }
        }

        var collected: [RemoteHistoricalSessionItem] = []
        var firstError: String?

        for task in tasks {
            if Task.isCancelled {
                tasks.forEach { $0.cancel() }
                return
            }
            switch await task.value {
            case .success(let batch):
                collected.append(contentsOf: batch)
            case .failure(let message):
                if firstError == nil {
                    firstError = message
                }
            }
        }

        guard !Task.isCancelled else { return }
        items = RemoteHistoricalSessionItem.sortNewestFirst(collected)
        if collected.isEmpty, let firstError {
            loadError = firstError
        }
    }

    private func resume(_ item: RemoteHistoricalSessionItem) async {
        guard resumingItemID == nil else { return }
        resumingItemID = item.id
        resumeError = nil
        onLaunchStarted()
        do {
            let validEffort: String? = {
                guard let reasoningEffort else { return nil }
                let supported = CodexMobileAgentCapabilities.launchEffortOptions(
                    for: item.agentID,
                    modelID: nil
                )
                return supported.contains(reasoningEffort) ? reasoningEffort.rawValue : nil
            }()
            try await observer.launch(
                deviceID: deviceID,
                agentID: item.agentID,
                modelID: "",
                cwd: item.cwd,
                task: "",
                mode: executionMode,
                resumeSessionID: item.session.id,
                reasoningEffort: validEffort,
                allowEmptyTask: true
            )
            resumingItemID = nil
            MobileHaptics.success()
            onResumed()
            dismiss()
        } catch {
            resumingItemID = nil
            onLaunchFailed()
            resumeError = error.localizedDescription
            MobileHaptics.error()
        }
    }

    private static let isoFractionalFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoStandardFormatter = ISO8601DateFormatter()

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    private static func relativeTimeString(from iso: String) -> String? {
        guard let date = isoFractionalFormatter.date(from: iso) ?? isoStandardFormatter.date(from: iso),
              date.timeIntervalSince1970 > 946_684_800 else {
            return nil
        }
        return relativeFormatter.localizedString(for: date, relativeTo: Date())
    }
}
