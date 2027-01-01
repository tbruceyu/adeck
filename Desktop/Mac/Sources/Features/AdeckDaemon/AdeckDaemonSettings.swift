#if os(macOS)
import AdeckHUD
import Foundation

/// Approval policy enforced by the local AdeckDaemon service for tool permission hooks.
enum AdeckDaemonPermissionPolicy: String, CaseIterable, Identifiable, Sendable {
    case ask
    case autoAllowRead = "auto_allow_read"
    case autoAllowAll = "auto_allow_all"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ask:
            String(localized: "Ask before actions")
        case .autoAllowRead:
            String(localized: "Auto-allow read-only")
        case .autoAllowAll:
            String(localized: "Auto-allow all")
        }
    }
}

/// Centralized persistent configuration for AdeckDaemon (driver CLI, model,
/// permission policy, working directory, and workspace roots). Synced directly
/// to the local AdeckDaemon service so Mac chat, bot channels, and cron jobs
/// share one canonical configuration.
@MainActor
final class AdeckDaemonSettings: ObservableObject {
    static let shared = AdeckDaemonSettings()

    nonisolated static let customWorkingDirectoryKey = "adeckDaemon.settings.workingDirectory"
    static let workspaceRootsKey = "adeckDaemon.settings.workspaceRoots"
    static let driverModelKey = "adeckDaemon.settings.driverModel"
    static let customArgumentsKey = "adeckDaemon.settings.customArguments"
    static let defaultWorkerProfileKey = "adeckDaemon.settings.defaultWorkerProfile"
    static let permissionPolicyKey = "adeckDaemon.settings.permissionPolicy"
    static let permissionModeKey = "adeckDaemon.settings.permissionMode"
    static let reasoningEffortKey = "adeckDaemon.settings.reasoningEffort"
    static let turnTimeoutMinutesKey = "adeckDaemon.settings.turnTimeoutMinutes"
    nonisolated static let debugPanelEnabledKey = "adeckDaemon.settings.debugPanelEnabled"

    static let defaultTurnTimeoutMinutes = 30
    static let maxTurnTimeoutMinutes = 1440

    private let defaults: UserDefaults
    private var catalogRefreshTasks: [String: Task<Void, Never>] = [:]
    private var daemonSyncTask: Task<Void, Never>?

    /// Live model catalogs detected from local CLI configs and caches
    /// (shared with the terminal right-sidebar `AgentLiveModelCatalogLoader`).
    @Published private(set) var detectedModelCatalogs: [String: AgentLiveModelCatalogSnapshot] = [:]

    /// Optional user-selected default workspace path for new AdeckDaemon turns.
    @Published var customWorkingDirectory: String {
        didSet {
            guard customWorkingDirectory != oldValue else { return }
            let trimmed = customWorkingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                defaults.removeObject(forKey: Self.customWorkingDirectoryKey)
            } else {
                defaults.set(trimmed, forKey: Self.customWorkingDirectoryKey)
            }
            if defaults === UserDefaults.standard {
                AdeckDaemonStore.shared.ensureWorkingDirectory()
                syncToDaemonIfNeeded()
            }
        }
    }

    /// Global permission approval policy applied to AdeckDaemon tool hooks.
    @Published var permissionPolicy: AdeckDaemonPermissionPolicy {
        didSet {
            guard permissionPolicy != oldValue else { return }
            defaults.set(permissionPolicy.rawValue, forKey: Self.permissionPolicyKey)
            if defaults === UserDefaults.standard {
                syncToDaemonIfNeeded()
            }
        }
    }

    /// Global execution permission mode passed to Bot coordinator CLI turns
    /// (Default permissions / Accept edits / Plan mode / Full access), matching
    /// AgentSession's composer permission mode selector.
    @Published var driverPermissionMode: AgentLivePermissionMode {
        didSet {
            guard driverPermissionMode != oldValue else { return }
            defaults.set(driverPermissionMode.rawValue, forKey: Self.permissionModeKey)
            if defaults === UserDefaults.standard {
                syncToDaemonIfNeeded()
            }
        }
    }

    /// Last reasoning effort explicitly selected by the user across Bot Settings,
    /// Global Settings, or the Bot composer. Preserved across model/engine switches
    /// so switching back restores the user's preferred effort; defaults to `.high`.
    @Published private(set) var lastSelectedReasoningEffort: AdeckDaemonReasoningEffort?

    func recordLastSelectedReasoningEffort(_ effort: AdeckDaemonReasoningEffort?) {
        if let effort {
            if lastSelectedReasoningEffort != effort {
                lastSelectedReasoningEffort = effort
            }
            defaults.set(effort.rawValue, forKey: Self.reasoningEffortKey)
        } else {
            if lastSelectedReasoningEffort != nil {
                lastSelectedReasoningEffort = nil
            }
            defaults.set("", forKey: Self.reasoningEffortKey)
        }
    }

    /// Per-turn coordinator timeout in minutes (`0` disables timeout).
    @Published var turnTimeoutMinutes: Int {
        didSet {
            let clamped = Self.clampedTurnTimeoutMinutes(turnTimeoutMinutes)
            if turnTimeoutMinutes != clamped {
                turnTimeoutMinutes = clamped
                return
            }
            guard turnTimeoutMinutes != oldValue else { return }
            defaults.set(turnTimeoutMinutes, forKey: Self.turnTimeoutMinutesKey)
            if defaults === UserDefaults.standard {
                syncToDaemonIfNeeded()
            }
        }
    }

    nonisolated static func clampedTurnTimeoutMinutes(_ minutes: Int) -> Int {
        max(0, min(maxTurnTimeoutMinutes, minutes))
    }

    nonisolated static func configuredTurnTimeoutMinutes(defaults: UserDefaults = .standard) -> Int {
        guard defaults.object(forKey: turnTimeoutMinutesKey) != nil else {
            return defaultTurnTimeoutMinutes
        }
        return clampedTurnTimeoutMinutes(defaults.integer(forKey: turnTimeoutMinutesKey))
    }

    /// Configured root folders for workspace discovery.
    @Published var workspaceRoots: [String] {
        didSet {
            guard workspaceRoots != oldValue else { return }
            defaults.set(workspaceRoots, forKey: Self.workspaceRootsKey)
        }
    }

    /// Extra CLI arguments appended to the configured AdeckDaemon engine.
    @Published var customArguments: [String] {
        didSet {
            guard customArguments != oldValue else { return }
            defaults.set(customArguments, forKey: Self.customArgumentsKey)
        }
    }

    /// Shows the AdeckDaemon Debug panel for inspecting internal coordinator turns,
    /// dispatched sub-agents, active tools, output tails, and daemon events.
    @Published var debugPanelEnabled: Bool {
        didSet {
            guard debugPanelEnabled != oldValue else { return }
            defaults.set(debugPanelEnabled, forKey: Self.debugPanelEnabledKey)
        }
    }

    nonisolated static func isDebugPanelEnabled(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.object(forKey: debugPanelEnabledKey) != nil else { return false }
        return defaults.bool(forKey: debugPanelEnabledKey)
    }

    /// Unified execution engine & default model profile passed to the local AdeckDaemon service.
    @Published var defaultWorkerProfile: AdeckDaemonAssignmentProfile {
        didSet {
            guard defaultWorkerProfile != oldValue else { return }
            if let data = try? JSONEncoder().encode(defaultWorkerProfile) {
                defaults.set(data, forKey: Self.defaultWorkerProfileKey)
            }
            defaults.set(defaultWorkerProfile.model ?? "", forKey: Self.driverModelKey)
            if defaults === UserDefaults.standard {
                syncToDaemonIfNeeded()
            }
        }
    }

    var driverEngineID: String {
        get {
            if let raw = defaultWorkerProfile.provider,
               let agent = ALAgentCatalog.agent(id: raw) {
                return agent.id
            }
            return ALAgentCatalog.claude.id
        }
        set {
            let newAgent = ALAgentCatalog.agent(id: newValue) ?? ALAgentCatalog.claude
            let oldAgent = driverAgent
            var copy = defaultWorkerProfile
            copy.provider = newAgent.id
            if oldAgent.id != newAgent.id {
                if let currentModel = copy.model,
                   !currentModel.isEmpty,
                   isKnownModel(currentModel, for: oldAgent),
                   !isKnownModel(currentModel, for: newAgent) {
                    copy.model = nil
                }
                let supportedEfforts = Self.supportedReasoningEfforts(
                    for: newAgent,
                    modelID: copy.model,
                    catalog: detectedCatalog(for: newAgent)
                )
                copy.reasoningEffort = Self.resolvedReasoningEffort(
                    supportedEfforts: supportedEfforts,
                    preferred: lastSelectedReasoningEffort ?? copy.reasoningEffort
                )
                let allowedModes = Self.selectablePermissionModes(for: newAgent)
                if !allowedModes.contains(driverPermissionMode) {
                    driverPermissionMode = .defaultMode
                }
            }
            defaultWorkerProfile = copy
        }
    }

    var driverAgent: ALAgent {
        ALAgentCatalog.agent(id: driverEngineID) ?? ALAgentCatalog.claude
    }

    var driverModelID: String {
        get { defaultWorkerProfile.model ?? "" }
        set {
            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            var copy = defaultWorkerProfile
            var extractedEffort: AdeckDaemonReasoningEffort?
            if trimmed.isEmpty {
                copy.model = nil
            } else if driverAgent.kind == .agy {
                let normalized = ALAgent.agyModelAndEffort(from: trimmed)
                copy.model = normalized.modelID.isEmpty ? trimmed : normalized.modelID
                if let extracted = normalized.effort,
                   let mapped = AdeckDaemonReasoningEffort(rawValue: extracted.rawValue) {
                    extractedEffort = mapped
                }
            } else {
                copy.model = trimmed
            }
            let supportedEfforts = Self.supportedReasoningEfforts(
                for: driverAgent,
                modelID: copy.model,
                catalog: detectedCatalog(for: driverAgent)
            )
            copy.reasoningEffort = Self.resolvedReasoningEffort(
                supportedEfforts: supportedEfforts,
                preferred: extractedEffort ?? lastSelectedReasoningEffort ?? copy.reasoningEffort
            )
            defaultWorkerProfile = copy
        }
    }

    var driverReasoningEffort: AdeckDaemonReasoningEffort? {
        get { defaultWorkerProfile.reasoningEffort }
        set {
            var copy = defaultWorkerProfile
            if let newValue {
                recordLastSelectedReasoningEffort(newValue)
                let supported = Self.supportedReasoningEfforts(
                    for: driverAgent,
                    modelID: copy.model,
                    catalog: detectedCatalog(for: driverAgent)
                )
                copy.reasoningEffort = Self.resolvedReasoningEffort(
                    supportedEfforts: supported,
                    preferred: newValue
                )
            } else {
                recordLastSelectedReasoningEffort(nil)
                copy.reasoningEffort = nil
            }
            defaultWorkerProfile = copy
        }
    }

    /// Resolves a concrete reasoning effort from the model's supported set,
    /// preferring `preferred` when supported, then `.high` (canonical default),
    /// then the first supported effort, or `nil` when unsupported.
    nonisolated static func resolvedReasoningEffort(
        supportedEfforts: [AdeckDaemonReasoningEffort],
        preferred: AdeckDaemonReasoningEffort?
    ) -> AdeckDaemonReasoningEffort? {
        guard !supportedEfforts.isEmpty else { return nil }
        if let preferred, supportedEfforts.contains(preferred) {
            return preferred
        }
        if supportedEfforts.contains(.high) {
            return .high
        }
        return supportedEfforts.first
    }

    /// Resolves the canonical reasoning effort for a given agent/model:
    /// explicit override (if supported) > last user selection (if supported) >
    /// global driver effort (if same agent & supported) > `.high` (if supported) >
    /// first supported effort. Returns `nil` when the agent/model supports no efforts.
    func preferredReasoningEffort(
        for agent: ALAgent,
        modelID: String?,
        catalog: AgentLiveModelCatalogSnapshot? = nil,
        explicit: AdeckDaemonReasoningEffort? = nil
    ) -> AdeckDaemonReasoningEffort? {
        let resolvedCatalog = catalog ?? detectedCatalog(for: agent)
        let supported = Self.supportedReasoningEfforts(
            for: agent,
            modelID: modelID,
            catalog: resolvedCatalog
        )
        guard !supported.isEmpty else { return nil }
        if let explicit, supported.contains(explicit) {
            return explicit
        }
        if let last = lastSelectedReasoningEffort, supported.contains(last) {
            return last
        }
        if agent.id == driverAgent.id,
           let global = driverReasoningEffort,
           supported.contains(global) {
            return global
        }
        return Self.resolvedReasoningEffort(supportedEfforts: supported, preferred: nil)
    }

    struct EffectiveExecutionSettings: Equatable, Sendable {
        let agent: ALAgent
        let modelID: String
        let reasoningEffort: AdeckDaemonReasoningEffort?
        let permissionMode: AgentLivePermissionMode
    }

    /// Resolves the canonical effective coordinator settings for a Bot (Bot
    /// override when set, otherwise global `AdeckDaemonSettings`), keeping the
    /// Bot composer, header subtitle, and turn runtime in strict 1-to-1 sync.
    func effectiveExecutionSettings(for bot: VaultAgentProfile?) -> EffectiveExecutionSettings {
        let botExec = bot?.defaultExecutor?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedAgent: ALAgent = {
            if let botExec, !botExec.isEmpty,
               let matched = VisualAgentPreferences.catalogAgent(forAnyID: botExec) {
                return matched
            }
            return driverAgent
        }()

        let rawBotModel = bot?.defaultModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawModel: String = {
            if let rawBotModel, !rawBotModel.isEmpty {
                return rawBotModel
            }
            return resolvedAgent.id == driverAgent.id ? driverModelID : ""
        }()

        var resolvedModel = rawModel
        var extractedEffort: AdeckDaemonReasoningEffort?
        if resolvedAgent.kind == .agy, !rawModel.isEmpty {
            let split = ALAgent.agyModelAndEffort(from: rawModel)
            if !split.modelID.isEmpty {
                resolvedModel = split.modelID
            }
            if let eff = split.effort {
                extractedEffort = AdeckDaemonReasoningEffort(rawValue: eff.rawValue)
            }
        }

        let catalog = detectedCatalog(for: resolvedAgent)
        let explicitEffort = AdeckDaemonReasoningEffort(rawConfigValue: bot?.defaultReasoningEffort)
            ?? extractedEffort
        let resolvedEffort = preferredReasoningEffort(
            for: resolvedAgent,
            modelID: resolvedModel.isEmpty ? nil : resolvedModel,
            catalog: catalog,
            explicit: explicitEffort
        )

        let allowedModes = Self.selectablePermissionModes(for: resolvedAgent)
        let rawPermissionMode = AgentLivePermissionMode(rawModeValue: bot?.defaultPermissionMode)
            ?? driverPermissionMode
        let resolvedPermissionMode = allowedModes.contains(rawPermissionMode)
            ? rawPermissionMode
            : (allowedModes.contains(.fullAccess) ? .fullAccess : .defaultMode)

        return EffectiveExecutionSettings(
            agent: resolvedAgent,
            modelID: resolvedModel,
            reasoningEffort: resolvedEffort,
            permissionMode: resolvedPermissionMode
        )
    }

    func effectiveDriverSummary(for bot: VaultAgentProfile?) -> String {
        let eff = effectiveExecutionSettings(for: bot)
        var parts = [eff.agent.displayName]
        if !eff.modelID.isEmpty {
            parts.append(modelDisplayName(for: eff.modelID, agent: eff.agent))
        }
        if let effort = eff.reasoningEffort {
            parts.append(effort.localizedTitle)
        }
        return parts.joined(separator: " · ")
    }

    nonisolated static func selectablePermissionModes(for agent: ALAgent) -> [AgentLivePermissionMode] {
        VisualAgentPreferences.selectablePermissionModes(for: agent)
    }

    var driverSummary: String {
        let agent = driverAgent
        let model = driverModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts = ["AdeckDaemon", agent.displayName]
        if !model.isEmpty {
            parts.append(modelDisplayName(for: model, agent: agent))
        }
        if let effort = driverReasoningEffort {
            parts.append(effort.localizedTitle)
        }
        return parts.joined(separator: " · ")
    }

    func detectedCatalog(for agent: ALAgent) -> AgentLiveModelCatalogSnapshot {
        detectedModelCatalogs[agent.id] ?? Self.fallbackCatalog(for: agent)
    }

    func models(for agent: ALAgent) -> [ALAgentModel] {
        let catalog = detectedCatalog(for: agent)
        var result: [ALAgentModel] = [.cliDefault]
        var seen = Set<String>([""])
        for option in catalog.options {
            let key = option.id.lowercased()
            guard seen.insert(key).inserted else { continue }
            result.append(ALAgentModel(id: option.id, displayName: option.displayName))
        }
        return result
    }

    func refreshDetectedModels(
        for agent: ALAgent? = nil,
        onUpdated: (@MainActor () -> Void)? = nil
    ) {
        let target = agent ?? driverAgent
        let workingDirectory = effectiveWorkingDirectoryURL.path
        catalogRefreshTasks[target.id]?.cancel()
        catalogRefreshTasks[target.id] = Task { @MainActor [weak self] in
            let loaded = await Task.detached(priority: .utility) {
                Self.loadModelCatalog(for: target, workingDirectory: workingDirectory)
            }.value
            guard let self, !Task.isCancelled else { return }
            self.catalogRefreshTasks[target.id] = nil
            if self.detectedModelCatalogs[target.id] != loaded {
                self.detectedModelCatalogs[target.id] = loaded
                onUpdated?()
            }
        }
    }

    func setDetectedCatalog(_ snapshot: AgentLiveModelCatalogSnapshot, for agentID: String) {
        detectedModelCatalogs[agentID] = snapshot
    }

    func modelDisplayName(for modelID: String, agent: ALAgent) -> String {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ALAgentModel.cliDefault.displayName }
        if let matched = detectedCatalog(for: agent).matchingOption(for: trimmed) {
            return matched.displayName
        }
        if let preset = agent.models.first(where: {
            !$0.id.isEmpty && $0.id.caseInsensitiveCompare(trimmed) == .orderedSame
        }) {
            return preset.displayName
        }
        return trimmed
    }

    func defaultModelPlaceholder(for agent: ALAgent) -> String {
        let catalog = detectedCatalog(for: agent)
        if let configuredLabel = Self.configuredDefaultLabel(from: catalog) {
            return String(format: String(localized: "Default (%@)"), configuredLabel)
        }
        return ALAgentModel.cliDefault.displayName
    }

    nonisolated static func configuredDefaultLabel(from catalog: AgentLiveModelCatalogSnapshot) -> String? {
        if let display = catalog.configuredDisplayName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !display.isEmpty {
            return display
        }
        if let id = catalog.configuredModelID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !id.isEmpty {
            return catalog.matchingOption(for: id)?.displayName ?? id
        }
        return nil
    }

    nonisolated static func loadModelCatalog(
        for agent: ALAgent,
        workingDirectory: String?,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> AgentLiveModelCatalogSnapshot {
        let raw = AgentLiveModelCatalogLoader.load(
            agentID: agent.id,
            workingDirectory: workingDirectory,
            homeDirectory: homeDirectory
        )
        return mergedCatalog(raw: raw, agent: agent)
    }

    nonisolated static func supportedReasoningEfforts(
        for agent: ALAgent,
        modelID: String?,
        catalog: AgentLiveModelCatalogSnapshot
    ) -> [AdeckDaemonReasoningEffort] {
        let engineEfforts = AdeckDaemonReasoningEffort.allCases.filter { effort in
            guard let catalogEffort = ALAgentReasoningEffort(rawValue: effort.rawValue) else {
                return false
            }
            return agent.supportedReasoningEfforts.contains(catalogEffort)
        }
        let trimmedModel = modelID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModelID = (trimmedModel?.isEmpty == false) ? trimmedModel : catalog.configuredModelID
        guard let effectiveModelID,
              let matched = catalog.matchingOption(for: effectiveModelID),
              let modelEfforts = matched.supportedEfforts else {
            return engineEfforts
        }
        let allowed = Set(modelEfforts.map(\.rawValue))
        return engineEfforts.filter { allowed.contains($0.rawValue) }
    }

    private func isKnownModel(_ modelID: String, for agent: ALAgent) -> Bool {
        if detectedCatalog(for: agent).matchingOption(for: modelID) != nil {
            return true
        }
        return agent.models.contains {
            !$0.id.isEmpty && $0.id.caseInsensitiveCompare(modelID) == .orderedSame
        }
    }

    private nonisolated static func fallbackCatalog(for agent: ALAgent) -> AgentLiveModelCatalogSnapshot {
        let presets = AgentLiveModelCatalogLoader.staticPresets(for: agent.id)
        let raw = AgentLiveModelCatalogSnapshot(
            options: presets,
            configuredModelID: nil,
            configuredEffort: nil,
            modelEfforts: [:]
        )
        return mergedCatalog(raw: raw, agent: agent)
    }

    private nonisolated static func mergedCatalog(
        raw: AgentLiveModelCatalogSnapshot,
        agent: ALAgent
    ) -> AgentLiveModelCatalogSnapshot {
        var options: [AgentLiveModelOption] = []
        var seenIDs = Set<String>()

        func appendOption(_ option: AgentLiveModelOption) {
            let key = option.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !key.isEmpty, seenIDs.insert(key).inserted else { return }
            options.append(option)
        }

        for option in raw.options {
            appendOption(option)
        }

        let needsStaticPresets = options.isEmpty
            || agent.kind == .claude
            || agent.kind == .codex
            || agent.kind == .traeCli
            || agent.kind == .cursor
            || agent.kind == .gemini
            || agent.kind == .agy
        if needsStaticPresets {
            let group: AgentLiveModelOption.Group = options.isEmpty ? .primary : .gateway
            for preset in agent.models where !preset.usesCLIDefault {
                appendOption(AgentLiveModelOption(
                    id: preset.id,
                    displayName: preset.displayName,
                    subtitle: preset.id,
                    group: group
                ))
            }
        }

        return AgentLiveModelCatalogSnapshot(
            options: options,
            configuredModelID: raw.configuredModelID,
            configuredDisplayName: raw.configuredDisplayName,
            configuredEffort: raw.configuredEffort,
            modelEfforts: raw.modelEfforts
        )
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.customWorkingDirectory = defaults.string(forKey: Self.customWorkingDirectoryKey) ?? ""
        let loadedPolicy = AdeckDaemonPermissionPolicy(
            rawValue: defaults.string(forKey: Self.permissionPolicyKey) ?? ""
        ) ?? .ask
        self.permissionPolicy = loadedPolicy
        if let rawMode = defaults.string(forKey: Self.permissionModeKey),
           let parsedMode = AgentLivePermissionMode(rawModeValue: rawMode) {
            self.driverPermissionMode = parsedMode
        } else {
            self.driverPermissionMode = .fullAccess
        }
        self.turnTimeoutMinutes = Self.configuredTurnTimeoutMinutes(defaults: defaults)
        self.workspaceRoots = defaults.stringArray(forKey: Self.workspaceRootsKey) ?? []
        self.customArguments = defaults.stringArray(forKey: Self.customArgumentsKey) ?? []
        self.debugPanelEnabled = Self.isDebugPanelEnabled(defaults: defaults)

        let persistedProfileData = defaults.data(forKey: Self.defaultWorkerProfileKey)
        var profile: AdeckDaemonAssignmentProfile
        if let data = persistedProfileData,
           let decoded = try? JSONDecoder().decode(AdeckDaemonAssignmentProfile.self, from: data) {
            profile = decoded
        } else {
            var initial = AdeckDaemonAssignmentProfile.managedDefault
            if let legacyDriverModel = defaults.string(forKey: Self.driverModelKey)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !legacyDriverModel.isEmpty {
                initial.model = legacyDriverModel
            }
            profile = initial
        }

        // Migrate legacy Antigravity effort-suffixed model IDs (such as
        // `gemini-4-neon-xhigh`) into clean base model + separate reasoning effort.
        if let provider = profile.provider,
           VisualAgentPreferences.catalogAgent(forAnyID: provider)?.kind == .agy,
           let savedModel = profile.model?.trimmingCharacters(in: .whitespacesAndNewlines),
           !savedModel.isEmpty {
            let split = ALAgent.agyModelAndEffort(from: savedModel)
            if !split.modelID.isEmpty, split.modelID != savedModel {
                profile.model = split.modelID
                if profile.reasoningEffort == nil,
                   let extracted = split.effort,
                   let mapped = AdeckDaemonReasoningEffort(rawValue: extracted.rawValue) {
                    profile.reasoningEffort = mapped
                }
            }
        }

        let rawSavedEffort = defaults.string(forKey: Self.reasoningEffortKey)
        let hasExplicitSavedEffort = rawSavedEffort != nil
        let parsedSavedEffort = AdeckDaemonReasoningEffort(rawConfigValue: rawSavedEffort)
        let initAgent = profile.provider.flatMap { ALAgentCatalog.agent(id: $0) } ?? ALAgentCatalog.claude
        let initSupportedEfforts = Self.supportedReasoningEfforts(
            for: initAgent,
            modelID: profile.model,
            catalog: Self.fallbackCatalog(for: initAgent)
        )

        if let parsedSavedEffort {
            self.lastSelectedReasoningEffort = parsedSavedEffort
            if profile.reasoningEffort == nil {
                profile.reasoningEffort = Self.resolvedReasoningEffort(
                    supportedEfforts: initSupportedEfforts,
                    preferred: parsedSavedEffort
                )
            }
        } else if !hasExplicitSavedEffort {
            if persistedProfileData != nil, let existingEffort = profile.reasoningEffort {
                self.lastSelectedReasoningEffort = existingEffort
            } else {
                self.lastSelectedReasoningEffort = nil
                if profile.reasoningEffort == nil {
                    profile.reasoningEffort = Self.resolvedReasoningEffort(
                        supportedEfforts: initSupportedEfforts,
                        preferred: nil
                    )
                }
            }
        } else {
            self.lastSelectedReasoningEffort = nil
        }

        self.defaultWorkerProfile = profile
    }

    func addCustomArguments(from raw: String) {
        let parsed = Self.parseCustomArguments(raw)
        guard !parsed.isEmpty else { return }
        customArguments.append(contentsOf: parsed)
    }

    func removeCustomArgument(at index: Int) {
        guard customArguments.indices.contains(index) else { return }
        customArguments.remove(at: index)
    }

    func resetCustomArguments() {
        customArguments = []
    }

    func customArguments(forAgentID agentID: String) -> [String] {
        guard agentID == driverEngineID else { return [] }
        return customArguments
    }

    nonisolated static func parseCustomArguments(_ raw: String) -> [String] {
        var result: [String] = []
        var current = ""
        var inSingleQuote = false
        var inDoubleQuote = false
        var escaping = false
        var hasToken = false

        for character in raw {
            if character == "\0" { continue }
            if escaping {
                current.append(character)
                escaping = false
                hasToken = true
                continue
            }
            if inSingleQuote {
                if character == "'" {
                    inSingleQuote = false
                } else {
                    current.append(character)
                    hasToken = true
                }
                continue
            }
            if inDoubleQuote {
                if character == "\"" {
                    inDoubleQuote = false
                } else if character == "\\" {
                    escaping = true
                } else {
                    current.append(character)
                    hasToken = true
                }
                continue
            }
            switch character {
            case "\\":
                escaping = true
                hasToken = true
            case "'":
                inSingleQuote = true
                hasToken = true
            case "\"":
                inDoubleQuote = true
                hasToken = true
            case let ch where ch.isWhitespace:
                if hasToken {
                    result.append(current)
                    current = ""
                    hasToken = false
                }
            default:
                current.append(character)
                hasToken = true
            }
        }
        if hasToken {
            result.append(current)
        }
        return result.filter { !$0.isEmpty }
    }

    nonisolated static func configuredWorkingDirectoryURL(defaults: UserDefaults = .standard) -> URL? {
        let trimmed = defaults.string(forKey: customWorkingDirectoryKey)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return nil }
        let expanded = (trimmed as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
    }

    var isUsingDefaultWorkingDirectory: Bool {
        customWorkingDirectory.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var effectiveWorkingDirectoryURL: URL {
        let trimmed = customWorkingDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let expanded = (trimmed as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL
        }
        return AdeckDaemonWorkspace.defaultDirectoryURL()
    }

    var effectiveWorkingDirectoryDisplayPath: String {
        AdeckDaemonWorkspace.displayPath(for: effectiveWorkingDirectoryURL)
    }

    /// Pushes current driver CLI, model, reasoning effort, permission mode,
    /// working directory, permission policy, and turn timeout to the local
    /// AdeckDaemon service so chat, bot channels, and cron jobs stay aligned.
    func syncToDaemonIfNeeded() {
        guard defaults === UserDefaults.standard else { return }
        let cli = driverEngineID
        let model = driverModelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let effort = driverReasoningEffort?.rawValue ?? ""
        let permissionMode = driverPermissionMode.rawValue
        let workspace = effectiveWorkingDirectoryURL.path
        let policy = permissionPolicy.rawValue
        let timeoutMinutes = turnTimeoutMinutes

        daemonSyncTask?.cancel()
        daemonSyncTask = Task {
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            _ = try? await AdeckDaemonClient.shared.updateConfig(
                defaultCoordinatorCLI: cli,
                defaultModel: model,
                defaultReasoningEffort: effort,
                defaultPermissionMode: permissionMode,
                defaultWorkspace: workspace,
                permissionPolicy: policy,
                turnTimeoutMinutes: timeoutMinutes
            )
            if !AdeckDaemonStore.shared.openAttentions.isEmpty {
                AdeckDaemonStore.shared.refreshAttentions()
            }
        }
    }

    func effectiveWorkspaceRoots(fileManager: FileManager = .default) -> [String] {
        var candidates: [String] = []
        if !workspaceRoots.isEmpty {
            candidates = workspaceRoots
        } else {
            let home = fileManager.homeDirectoryForCurrentUser
            candidates = [
                "Projects", "Code", "Developer", "Workspace", "Workspaces", "src", "repos", "git",
            ].map { home.appendingPathComponent($0, isDirectory: true).path }
        }
        var seen = Set<String>()
        var result: [String] = []
        for raw in candidates {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let expanded = (trimmed as NSString).expandingTildeInPath
            let canonical = URL(fileURLWithPath: expanded, isDirectory: true)
                .standardizedFileURL.resolvingSymlinksInPath().path
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: canonical, isDirectory: &isDirectory),
                  isDirectory.boolValue,
                  seen.insert(canonical).inserted else { continue }
            result.append(canonical)
        }
        return result
    }

    func addWorkspaceRoot(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let expanded = (trimmed as NSString).expandingTildeInPath
        let canonical = URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.path
        guard !workspaceRoots.contains(canonical) else { return }
        workspaceRoots.append(canonical)
    }

    func removeWorkspaceRoot(_ path: String) {
        workspaceRoots.removeAll { $0 == path }
    }

    func resetWorkingDirectoryToDefault() {
        customWorkingDirectory = ""
    }

    /// Registers all AdeckDaemon settings into the shared `AdeckSettingsRegistry`
    /// so `adeck +ctl config` reads and mutates the exact same canonical state
    /// (including live daemon sync) as Settings > AdeckDaemon.
    func registerInSettingsRegistry(_ registry: AdeckSettingsRegistry = .shared) {
        let engineIDs = ALAgentCatalog.all.map(\.id)
        let effortValues = [""] + AdeckDaemonReasoningEffort.allCases.map(\.rawValue)

        registry.registerExternal([
            AdeckSettingDescriptor(
                key: "adeck_daemon.working-directory",
                aliases: [Self.customWorkingDirectoryKey],
                category: .adeckDaemon,
                valueType: .string,
                effect: .instant,
                defaultValue: .string(""),
                backing: .userDefaults(Self.customWorkingDirectoryKey),
                description: "Default workspace path for AdeckDaemon turns (empty uses ~/.adeck/daemon/workspace).",
                getter: { [weak self] in .string(self?.customWorkingDirectory ?? "") },
                setter: { [weak self] value in
                    guard let self, case .string(let path) = value else {
                        throw AdeckSettingsError.invalidValue(key: "adeck_daemon.working-directory", message: "expected string")
                    }
                    self.customWorkingDirectory = path
                    return AdeckSettingApplyOutcome()
                }
            ),
            AdeckSettingDescriptor(
                key: "adeck_daemon.permission-policy",
                aliases: [Self.permissionPolicyKey],
                category: .adeckDaemon,
                valueType: .enumeration(AdeckDaemonPermissionPolicy.allCases.map(\.rawValue)),
                effect: .instant,
                defaultValue: .string(AdeckDaemonPermissionPolicy.ask.rawValue),
                backing: .userDefaults(Self.permissionPolicyKey),
                description: "Tool approval policy for AdeckDaemon hooks (ask | auto_allow_read | auto_allow_all).",
                getter: { [weak self] in .string(self?.permissionPolicy.rawValue ?? AdeckDaemonPermissionPolicy.ask.rawValue) },
                setter: { [weak self] value in
                    guard let self, case .string(let raw) = value,
                          let policy = AdeckDaemonPermissionPolicy(rawValue: raw) else {
                        throw AdeckSettingsError.invalidValue(
                            key: "adeck_daemon.permission-policy",
                            message: "expected ask, auto_allow_read, or auto_allow_all"
                        )
                    }
                    self.permissionPolicy = policy
                    return AdeckSettingApplyOutcome()
                }
            ),
            AdeckSettingDescriptor(
                key: "adeck_daemon.permission-mode",
                aliases: [Self.permissionModeKey],
                category: .adeckDaemon,
                valueType: .enumeration([
                    AgentLivePermissionMode.defaultMode.rawValue,
                    AgentLivePermissionMode.acceptEdits.rawValue,
                    AgentLivePermissionMode.plan.rawValue,
                    AgentLivePermissionMode.fullAccess.rawValue,
                ]),
                effect: .instant,
                defaultValue: .string(AgentLivePermissionMode.fullAccess.rawValue),
                backing: .userDefaults(Self.permissionModeKey),
                description: "Execution permission mode for Bot coordinator turns (defaultMode | acceptEdits | plan | fullAccess).",
                getter: { [weak self] in .string(self?.driverPermissionMode.rawValue ?? AgentLivePermissionMode.fullAccess.rawValue) },
                setter: { [weak self] value in
                    guard let self, case .string(let raw) = value,
                          let mode = AgentLivePermissionMode(rawModeValue: raw),
                          mode != .readOnly else {
                        throw AdeckSettingsError.invalidValue(
                            key: "adeck_daemon.permission-mode",
                            message: "expected defaultMode, acceptEdits, plan, or fullAccess"
                        )
                    }
                    self.driverPermissionMode = mode
                    return AdeckSettingApplyOutcome()
                }
            ),
            AdeckSettingDescriptor(
                key: "adeck_daemon.turn-timeout-minutes",
                aliases: [Self.turnTimeoutMinutesKey],
                category: .adeckDaemon,
                valueType: .int(min: 0, max: Self.maxTurnTimeoutMinutes),
                effect: .instant,
                defaultValue: .int(Self.defaultTurnTimeoutMinutes),
                backing: .userDefaults(Self.turnTimeoutMinutesKey),
                description: "Per-turn coordinator timeout in minutes (0 disables timeout).",
                getter: { [weak self] in .int(self?.turnTimeoutMinutes ?? Self.defaultTurnTimeoutMinutes) },
                setter: { [weak self] value in
                    guard let self, case .int(let minutes) = value,
                          minutes >= 0 && minutes <= Self.maxTurnTimeoutMinutes else {
                        throw AdeckSettingsError.invalidValue(
                            key: "adeck_daemon.turn-timeout-minutes",
                            message: "expected integer between 0 and \(Self.maxTurnTimeoutMinutes)"
                        )
                    }
                    self.turnTimeoutMinutes = minutes
                    return AdeckSettingApplyOutcome()
                }
            ),
            AdeckSettingDescriptor(
                key: "adeck_daemon.driver-engine",
                aliases: [Self.defaultWorkerProfileKey],
                category: .adeckDaemon,
                valueType: .enumeration(engineIDs),
                effect: .instant,
                defaultValue: .string(ALAgentCatalog.claude.id),
                backing: .userDefaults(Self.defaultWorkerProfileKey),
                description: "Coordinator CLI engine powering AdeckDaemon turns.",
                getter: { [weak self] in .string(self?.driverEngineID ?? ALAgentCatalog.claude.id) },
                setter: { [weak self] value in
                    guard let self, case .string(let engineID) = value else {
                        throw AdeckSettingsError.invalidValue(key: "adeck_daemon.driver-engine", message: "expected engine id")
                    }
                    self.driverEngineID = engineID
                    return AdeckSettingApplyOutcome()
                }
            ),
            AdeckSettingDescriptor(
                key: "adeck_daemon.driver-model",
                aliases: [Self.driverModelKey],
                category: .adeckDaemon,
                valueType: .string,
                effect: .instant,
                defaultValue: .string(""),
                backing: .userDefaults(Self.driverModelKey),
                description: "Default model identifier for the AdeckDaemon driver engine (empty uses CLI default).",
                getter: { [weak self] in .string(self?.driverModelID ?? "") },
                setter: { [weak self] value in
                    guard let self, case .string(let modelID) = value else {
                        throw AdeckSettingsError.invalidValue(key: "adeck_daemon.driver-model", message: "expected string")
                    }
                    self.driverModelID = modelID
                    return AdeckSettingApplyOutcome()
                }
            ),
            AdeckSettingDescriptor(
                key: "adeck_daemon.reasoning-effort",
                aliases: [Self.reasoningEffortKey],
                category: .adeckDaemon,
                valueType: .enumeration(effortValues),
                effect: .instant,
                defaultValue: .string(AdeckDaemonReasoningEffort.high.rawValue),
                backing: .userDefaults(Self.reasoningEffortKey),
                description: "Default reasoning effort level for AdeckDaemon (defaults to high; empty uses model default).",
                getter: { [weak self] in .string(self?.defaultWorkerProfile.reasoningEffort?.rawValue ?? "") },
                setter: { [weak self] value in
                    guard let self, case .string(let raw) = value else {
                        throw AdeckSettingsError.invalidValue(key: "adeck_daemon.reasoning-effort", message: "expected effort level")
                    }
                    if raw.isEmpty {
                        self.driverReasoningEffort = nil
                    } else if let effort = AdeckDaemonReasoningEffort(rawValue: raw) {
                        self.driverReasoningEffort = effort
                    } else {
                        throw AdeckSettingsError.invalidValue(key: "adeck_daemon.reasoning-effort", message: "expected effort level")
                    }
                    return AdeckSettingApplyOutcome()
                }
            ),
            AdeckSettingDescriptor(
                key: "adeck_daemon.workspace-roots",
                aliases: [Self.workspaceRootsKey],
                category: .adeckDaemon,
                valueType: .stringList,
                effect: .instant,
                defaultValue: .stringList([]),
                backing: .userDefaults(Self.workspaceRootsKey),
                description: "Configured root folders for AdeckDaemon workspace discovery.",
                getter: { [weak self] in .stringList(self?.workspaceRoots ?? []) },
                setter: { [weak self] value in
                    guard let self, case .stringList(let roots) = value else {
                        throw AdeckSettingsError.invalidValue(key: "adeck_daemon.workspace-roots", message: "expected string list")
                    }
                    self.workspaceRoots = roots
                    return AdeckSettingApplyOutcome()
                }
            ),
            AdeckSettingDescriptor(
                key: "adeck_daemon.custom-arguments",
                aliases: [Self.customArgumentsKey],
                category: .adeckDaemon,
                valueType: .stringList,
                effect: .instant,
                defaultValue: .stringList([]),
                backing: .userDefaults(Self.customArgumentsKey),
                description: "Extra CLI arguments appended to the configured AdeckDaemon driver engine.",
                getter: { [weak self] in .stringList(self?.customArguments ?? []) },
                setter: { [weak self] value in
                    guard let self, case .stringList(let args) = value else {
                        throw AdeckSettingsError.invalidValue(key: "adeck_daemon.custom-arguments", message: "expected string list")
                    }
                    self.customArguments = args
                    return AdeckSettingApplyOutcome()
                }
            ),
            AdeckSettingDescriptor(
                key: "adeck_daemon.debug-panel-enabled",
                aliases: [Self.debugPanelEnabledKey],
                category: .adeckDaemon,
                valueType: .bool,
                effect: .instant,
                defaultValue: .bool(false),
                backing: .userDefaults(Self.debugPanelEnabledKey),
                description: "Show the AdeckDaemon internal debug panel in the AdeckDaemon workspace.",
                getter: { [weak self] in .bool(self?.debugPanelEnabled ?? false) },
                setter: { [weak self] value in
                    guard let self, case .bool(let enabled) = value else {
                        throw AdeckSettingsError.invalidValue(key: "adeck_daemon.debug-panel-enabled", message: "expected bool")
                    }
                    self.debugPanelEnabled = enabled
                    return AdeckSettingApplyOutcome()
                }
            ),
        ])
    }
}

#endif
