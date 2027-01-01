import SwiftUI

/// Pure helper namespace for resolving Bot composer engine/model/effort/mode/workspace
/// metadata so `BotChatSheet` stays modular and directly unit-testable.
enum BotComposerSupport {
    struct EngineOption: Identifiable, Equatable, Sendable {
        let id: String
        let displayName: String
    }

    static let fallbackEngines: [EngineOption] = [
        EngineOption(id: "claude", displayName: "Claude Code"),
        EngineOption(id: "codex", displayName: "Codex"),
        EngineOption(id: "agy", displayName: "Antigravity"),
        EngineOption(id: "traecli", displayName: "TraeCli"),
        EngineOption(id: "cursor", displayName: "Cursor"),
    ]

    static func engineOptions(
        catalog: RemoteAgentCatalog,
        activeEngineID: String
    ) -> [EngineOption] {
        var result: [EngineOption] = []
        var seen = Set<String>()
        for agent in catalog.agents {
            let key = canonicalEngineID(agent.id)
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            result.append(EngineOption(id: agent.id, displayName: agent.display_name))
        }
        if result.isEmpty {
            result = fallbackEngines
            seen = Set(result.map { canonicalEngineID($0.id) })
        }
        let activeCanonical = canonicalEngineID(activeEngineID)
        if !activeCanonical.isEmpty, !seen.contains(activeCanonical) {
            result.insert(
                EngineOption(id: activeEngineID, displayName: engineDisplayName(for: activeEngineID, catalog: catalog)),
                at: 0
            )
        }
        return result
    }

    static func canonicalEngineID(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude", "claude-code": return "claude"
        case "codex": return "codex"
        case "agy", "antigravity", "google-antigravity", "antigravity-cli", "googleantigravity": return "agy"
        case "traecli", "traex", "trae": return "traecli"
        case "cursor", "cursor-cli", "cursor-agent": return "cursor"
        default: return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
    }

    static func engineDisplayName(for engineID: String, catalog: RemoteAgentCatalog) -> String {
        let canonical = canonicalEngineID(engineID)
        if let matched = catalog.agents.first(where: {
            canonicalEngineID($0.id) == canonical
        }) {
            return matched.display_name
        }
        if let fallback = fallbackEngines.first(where: { canonicalEngineID($0.id) == canonical }) {
            return fallback.displayName
        }
        let trimmed = engineID.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Claude Code" : trimmed
    }

    static func catalogModels(
        for engineID: String,
        catalog: RemoteAgentCatalog
    ) -> [RemoteAgentCatalogModel] {
        let canonical = canonicalEngineID(engineID)
        return catalog.agents.first(where: {
            canonicalEngineID($0.id) == canonical
                || $0.id.caseInsensitiveCompare(engineID) == .orderedSame
        })?.models ?? []
    }

    static func modelDisplayLabel(
        modelID: String?,
        engineID: String,
        catalog: RemoteAgentCatalog
    ) -> String {
        guard let raw = modelID?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return String(localized: "Model")
        }
        if let matched = catalogModels(for: engineID, catalog: catalog).first(where: {
            $0.id.caseInsensitiveCompare(raw) == .orderedSame
                || $0.display_name.caseInsensitiveCompare(raw) == .orderedSame
        }) {
            return matched.display_name
        }
        return raw
    }

    static func effortOptions(
        for engineID: String,
        modelID: String?,
        catalog: RemoteAgentCatalog
    ) -> [CodexMobileEffortOption] {
        let caps = CodexMobileAgentCapabilities.forAgent(engineID)
        let matchedModel = modelID.flatMap { raw in
            catalogModels(for: engineID, catalog: catalog).first(where: {
                $0.id.caseInsensitiveCompare(raw) == .orderedSame
                    || $0.display_name.caseInsensitiveCompare(raw) == .orderedSame
            })
        }
        return caps.liveEffortOptions(
            agentSource: engineID,
            modelID: modelID,
            catalogModel: matchedModel
        )
    }

    static func workspaceDisplayName(for path: String?) -> String {
        guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return String(localized: "Workspace")
        }
        let last = URL(fileURLWithPath: raw).lastPathComponent
        return last.isEmpty ? raw : last
    }

    static func slashCommands(
        for engineID: String,
        catalog: RemoteAgentCatalog,
        skills: [RemoteAgentSkill]
    ) -> [AgentSlashCommandOption] {
        let common = CodexMobileAgentCapabilities.slashCommands(for: engineID, catalog: catalog)
        var seen = Set(common.map { $0.name.lowercased() })
        let skillCommands = skills.compactMap { skill -> AgentSlashCommandOption? in
            let name = skill.name.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { return nil }
            return AgentSlashCommandOption(name: name, description: skill.description)
        }
        return common + skillCommands
    }

    static func inlineCompletions(
        trigger: CodexMobileTrigger?,
        engineID: String,
        workspaceFiles: [String],
        slashCommands: [AgentSlashCommandOption],
        skills: [RemoteAgentSkill]
    ) -> (header: String, items: [CodexMobileCompletionItem]) {
        guard let trigger else { return ("", []) }
        let caps = CodexMobileAgentCapabilities.forAgent(engineID)
        switch trigger {
        case .fileMention(_, let query):
            let matches = CodexMobileWorkspaceFileCache.search(query: query, in: workspaceFiles, limit: 8)
            let items = matches.map { name in
                CodexMobileCompletionItem(
                    id: "file::\(name)",
                    title: name,
                    subtitle: nil,
                    iconName: name.hasSuffix("/") ? "folder" : "doc.text",
                    kind: .file(relativePath: name)
                )
            }
            return (String(localized: "Workspace Files"), items)

        case .slashCommand(_, let query):
            let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
            var scored: [(score: Int, order: Int, item: CodexMobileCompletionItem)] = []
            for (idx, cmd) in slashCommands.enumerated() {
                if let score = CodexMobileAgentCapabilities.matchScore(
                    query: trimmedQuery,
                    name: cmd.name,
                    description: cmd.description
                ) {
                    scored.append((
                        score: score,
                        order: idx,
                        item: CodexMobileCompletionItem(
                            id: "cmd::\(cmd.name)",
                            title: "/\(cmd.name)",
                            subtitle: cmd.description.isEmpty ? nil : cmd.description,
                            iconName: "command",
                            kind: .slashCommand(name: cmd.name, insertsSpace: cmd.insertsSpace)
                        )
                    ))
                }
            }
            if !trimmedQuery.isEmpty {
                scored.sort { lhs, rhs in
                    if lhs.score != rhs.score { return lhs.score > rhs.score }
                    return lhs.order < rhs.order
                }
            }
            return (String(localized: "Commands & Skills"), Array(scored.prefix(60).map(\.item)))

        case .skillMention(_, let query):
            let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let prefix = caps.skillPrefix ?? "$"
            var scored: [(score: Int, order: Int, item: CodexMobileCompletionItem)] = []
            for (idx, skill) in skills.enumerated() {
                let clean = skill.name.trimmingCharacters(in: CharacterSet(charactersIn: "/$"))
                if let score = CodexMobileAgentCapabilities.matchScore(
                    query: trimmedQuery,
                    name: clean,
                    description: skill.description
                ) {
                    scored.append((
                        score: score,
                        order: idx,
                        item: CodexMobileCompletionItem(
                            id: "skill::\(clean)",
                            title: "\(prefix)\(clean)",
                            subtitle: skill.description.isEmpty ? nil : skill.description,
                            iconName: "wand.and.sparkles",
                            kind: .skill(name: clean, prefix: prefix)
                        )
                    ))
                }
            }
            if !trimmedQuery.isEmpty {
                scored.sort { lhs, rhs in
                    if lhs.score != rhs.score { return lhs.score > rhs.score }
                    return lhs.order < rhs.order
                }
            }
            return (String(localized: "Skills"), Array(scored.prefix(60).map(\.item)))
        }
    }
}

/// Scrollable configuration chip bar inside `BotChatSheet`'s `CodexComposerView`,
/// matching both the normal Agent dialog (`CodexWorkspaceShellView`) and macOS
/// Bot composer (`AdeckDaemonComposerView`).
struct BotComposerLeadingChips: View {
    let effective: EffectiveBotExecution
    let overrides: BotExecutionOverrides
    let catalog: RemoteAgentCatalog
    let isOffline: Bool
    let onSelectEngine: (String?) -> Void
    let onOpenModelPicker: () -> Void
    let onSelectEffort: (CodexMobileEffortOption?) -> Void
    let onSelectPermissionMode: (CodexMobilePermissionMode?) -> Void
    let onSelectWorkspace: (String?) -> Void
    let onOpenDirectoryBrowser: () -> Void

    private var capabilities: CodexMobileAgentCapabilities {
        CodexMobileAgentCapabilities.forAgent(effective.coordinatorCLI)
    }

    private var engineOptions: [BotComposerSupport.EngineOption] {
        BotComposerSupport.engineOptions(
            catalog: catalog,
            activeEngineID: effective.coordinatorCLI
        )
    }

    private var effortOptions: [CodexMobileEffortOption] {
        BotComposerSupport.effortOptions(
            for: effective.coordinatorCLI,
            modelID: effective.modelID,
            catalog: catalog
        )
    }

    private var activeEffort: CodexMobileEffortOption? {
        CodexMobileEffortOption(rawConfigValue: effective.reasoningEffort)
    }

    private var activePermissionMode: CodexMobilePermissionMode {
        CodexMobilePermissionMode(rawModeValue: effective.permissionMode) ?? .defaultMode
    }

    private var hasEngineOverride: Bool {
        overrides.coordinatorCLI?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private var hasModelOverride: Bool {
        overrides.model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private var hasWorkspaceOverride: Bool {
        overrides.workspacePath?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    var body: some View {
        if !isOffline {
            engineChip
            modelChip
            if !effortOptions.isEmpty {
                effortChip
            }
            if !capabilities.modes.isEmpty {
                permissionModeChip
            }
            workspaceChip
        }
    }

    private var engineChip: some View {
        let activeCanonical = BotComposerSupport.canonicalEngineID(effective.coordinatorCLI)
        return Menu {
            if hasEngineOverride {
                Button {
                    onSelectEngine(nil)
                } label: {
                    Label("Bot default", systemImage: "arrow.uturn.backward")
                }
                Divider()
            }
            ForEach(engineOptions) { option in
                let isSelected = BotComposerSupport.canonicalEngineID(option.id) == activeCanonical
                Button {
                    onSelectEngine(option.id)
                } label: {
                    if isSelected {
                        Label(option.displayName, systemImage: "checkmark")
                    } else {
                        Text(option.displayName)
                    }
                }
            }
        } label: {
            CodexComposerChipLabel(
                icon: "cpu",
                text: BotComposerSupport.engineDisplayName(for: effective.coordinatorCLI, catalog: catalog),
                showChevron: true,
                tint: hasEngineOverride ? Theme.accent : nil
            )
        }
    }

    private var modelChip: some View {
        Button(action: onOpenModelPicker) {
            CodexComposerChipLabel(
                icon: "sparkles",
                text: BotComposerSupport.modelDisplayLabel(
                    modelID: effective.modelID,
                    engineID: effective.coordinatorCLI,
                    catalog: catalog
                ),
                showChevron: true,
                tint: hasModelOverride ? Theme.accent : nil
            )
        }
        .buttonStyle(.plain)
    }

    private var effortChip: some View {
        Menu {
            if overrides.reasoningEffort != nil {
                Button {
                    onSelectEffort(nil)
                } label: {
                    Label("Bot default", systemImage: "arrow.uturn.backward")
                }
                Divider()
            }
            ForEach(effortOptions) { option in
                Button {
                    onSelectEffort(option)
                } label: {
                    if activeEffort == option {
                        Label(option.localizedTitle, systemImage: "checkmark")
                    } else {
                        Text(option.localizedTitle)
                    }
                }
            }
        } label: {
            CodexComposerChipLabel(
                icon: "bolt",
                text: activeEffort?.localizedTitle ?? String(localized: "Thinking Depth"),
                showChevron: true,
                tint: activeEffort != nil ? Theme.accent : nil
            )
        }
    }

    private var permissionModeChip: some View {
        Menu {
            if overrides.permissionMode != nil {
                Button {
                    onSelectPermissionMode(nil)
                } label: {
                    Label("Bot default", systemImage: "arrow.uturn.backward")
                }
                Divider()
            }
            ForEach(capabilities.modes) { mode in
                Button {
                    onSelectPermissionMode(mode)
                } label: {
                    if activePermissionMode == mode {
                        Label(mode.localizedTitle, systemImage: "checkmark")
                    } else {
                        Label(mode.localizedTitle, systemImage: mode.iconName)
                    }
                }
            }
        } label: {
            CodexComposerChipLabel(
                icon: activePermissionMode.iconName,
                text: activePermissionMode.localizedTitle,
                showChevron: true,
                tint: activePermissionMode.isWarning
                    ? Theme.warning
                    : ((activePermissionMode == .plan || activePermissionMode == .acceptEdits) ? Theme.accent : nil)
            )
        }
    }

    private var workspaceChip: some View {
        let currentWorkspace = effective.workspacePath
        return Menu {
            if hasWorkspaceOverride {
                Button {
                    onSelectWorkspace(nil)
                } label: {
                    Label("Bot default", systemImage: "arrow.uturn.backward")
                }
                Divider()
            }
            if !catalog.common_project_directories.isEmpty {
                Section("Common Projects") {
                    ForEach(catalog.common_project_directories.prefix(6)) { project in
                        let label = URL(fileURLWithPath: project.path).lastPathComponent
                        Button {
                            onSelectWorkspace(project.path)
                        } label: {
                            if currentWorkspace == project.path {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                }
            } else if !catalog.workspaces.isEmpty {
                Section("Workspaces") {
                    ForEach(catalog.workspaces.prefix(6), id: \.self) { path in
                        let label = URL(fileURLWithPath: path).lastPathComponent
                        Button {
                            onSelectWorkspace(path)
                        } label: {
                            if currentWorkspace == path {
                                Label(label, systemImage: "checkmark")
                            } else {
                                Text(label)
                            }
                        }
                    }
                }
            }
            Divider()
            Button(action: onOpenDirectoryBrowser) {
                Label("Browse…", systemImage: "folder")
            }
        } label: {
            CodexComposerChipLabel(
                icon: "folder",
                text: BotComposerSupport.workspaceDisplayName(for: currentWorkspace),
                showChevron: true,
                tint: hasWorkspaceOverride ? Theme.accent : nil
            )
        }
    }
}

/// Model & Thinking Depth picker sheet for Bot chats, mirroring `LiveModelPickerSheet`
/// with an optional "Use Bot Default" reset action when a per-Bot model override is active.
struct BotModelPickerSheet: View {
    let models: [RemoteAgentCatalogModel]
    let currentModelID: String?
    var effortOptions: [CodexMobileEffortOption] = []
    var currentEffort: CodexMobileEffortOption? = nil
    var onSelectEffort: ((CodexMobileEffortOption) -> Void)? = nil
    var onResetToDefault: (() -> Void)? = nil
    let onSelect: (String, String, CodexMobileEffortOption?) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var customModel = ""
    @State private var selectedEffort: CodexMobileEffortOption?

    init(
        models: [RemoteAgentCatalogModel],
        currentModelID: String?,
        effortOptions: [CodexMobileEffortOption] = [],
        currentEffort: CodexMobileEffortOption? = nil,
        onSelectEffort: ((CodexMobileEffortOption) -> Void)? = nil,
        onResetToDefault: (() -> Void)? = nil,
        onSelect: @escaping (String, String, CodexMobileEffortOption?) -> Void
    ) {
        self.models = models
        self.currentModelID = currentModelID
        self.effortOptions = effortOptions
        self.currentEffort = currentEffort
        self.onSelectEffort = onSelectEffort
        self.onResetToDefault = onResetToDefault
        self.onSelect = onSelect
        _selectedEffort = State(initialValue: currentEffort)
    }

    private var selectableModels: [RemoteAgentCatalogModel] {
        models.filter { !$0.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private var filtered: [RemoteAgentCatalogModel] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return selectableModels }
        return selectableModels.filter {
            $0.display_name.lowercased().contains(q) || $0.id.lowercased().contains(q)
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if !effortOptions.isEmpty {
                    Section(header: Text("Thinking Depth")) {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(effortOptions) { option in
                                    let isSelected = selectedEffort == option
                                    Button {
                                        selectedEffort = option
                                        onSelectEffort?(option)
                                    } label: {
                                        HStack(spacing: 5) {
                                            Image(systemName: "bolt.fill")
                                                .font(.system(size: 10, weight: .semibold))
                                            Text(option.localizedTitle)
                                                .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                                        }
                                        .foregroundStyle(isSelected ? .white : Theme.textPrimary)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 7)
                                        .background(
                                            isSelected ? Theme.accent : Theme.surfaceRaised,
                                            in: Capsule()
                                        )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }

                if let onResetToDefault {
                    Section {
                        Button {
                            onResetToDefault()
                            dismiss()
                        } label: {
                            Label(String(localized: "Use Bot Default"), systemImage: "arrow.uturn.backward")
                                .foregroundStyle(Theme.accentForeground)
                        }
                    }
                }

                Section(header: Text("Custom Model")) {
                    HStack(spacing: 8) {
                        TextField(String(localized: "Model ID (e.g. gpt-5.4, sonnet)"), text: $customModel)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(size: 14, design: .monospaced))
                        Button(String(localized: "Switch")) {
                            let trimmed = customModel.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            onSelect(trimmed, trimmed, nil)
                        }
                        .disabled(customModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }

                if !filtered.isEmpty {
                    Section(header: Text("Available Models")) {
                        ForEach(filtered) { model in
                            let isCurrent = currentModelID?.caseInsensitiveCompare(model.id) == .orderedSame
                            Button {
                                onSelect(model.id, model.display_name, nil)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(model.display_name)
                                            .font(.system(size: 15, weight: isCurrent ? .semibold : .regular))
                                            .foregroundStyle(Theme.textPrimary)
                                        if model.id != model.display_name {
                                            Text(model.id)
                                                .font(.system(size: 12, design: .monospaced))
                                                .foregroundStyle(Theme.textSecondary)
                                        }
                                    }
                                    Spacer()
                                    if isCurrent {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Theme.accent)
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: Text("Search models…"))
            .navigationTitle(Text("Model & Thinking Depth"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(String(localized: "Done")) { dismiss() }
                }
            }
        }
    }
}
