#if os(macOS)
import Foundation

// MARK: - Bot Management & Operations (`adeck +ctl bot ...`)

extension AgentControlServer {
    private static let maxSystemPromptBytes = 65_536

    // MARK: - Pure Validation & Serialization Helpers

    nonisolated static func normalizeBotHandle(_ raw: String) -> Result<String, AgentControlError> {
        var trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("@") {
            trimmed.removeFirst()
            trimmed = trimmed.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let lowered = trimmed.lowercased()
        guard !lowered.isEmpty else {
            return .failure(AgentControlError("bot name must not be empty"))
        }
        guard lowered.count <= 64 else {
            return .failure(AgentControlError("bot name must be at most 64 characters"))
        }
        let scalars = Array(lowered.unicodeScalars)
        guard let first = scalars.first,
              (first >= "a" && first <= "z") || (first >= "0" && first <= "9") else {
            return .failure(AgentControlError("bot name '\(lowered)' must start with an ASCII letter or digit"))
        }
        for scalar in scalars {
            let valid = (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "-" || scalar == "_" || scalar == "."
            if !valid {
                return .failure(AgentControlError(
                    "bot name '\(lowered)' may only contain lowercase letters, digits, '-', '_', and '.'"
                ))
            }
        }
        return .success(lowered)
    }

    nonisolated static func resolvePathArgument(_ raw: String, callerCwd: String?) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let expanded = (trimmed as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") {
            return URL(fileURLWithPath: expanded).standardizedFileURL.path
        }
        if let cwd = nonEmpty(callerCwd) {
            return URL(fileURLWithPath: cwd).appendingPathComponent(expanded).standardizedFileURL.path
        }
        return URL(fileURLWithPath: expanded).standardizedFileURL.path
    }

    nonisolated static func loadSystemPromptOverride(
        from params: [String: Any]
    ) -> Result<(present: Bool, value: String), AgentControlError> {
        let hasInline = params["system_prompt"] != nil
        let hasFile = params["system_prompt_file"] != nil
        if hasInline && hasFile {
            return .failure(AgentControlError("Specify either system_prompt or system_prompt_file, not both."))
        }
        if hasInline {
            guard let text = params["system_prompt"] as? String else {
                return .failure(AgentControlError("system_prompt must be a string"))
            }
            guard text.utf8.count <= maxSystemPromptBytes else {
                return .failure(AgentControlError("system_prompt exceeds \(maxSystemPromptBytes) bytes"))
            }
            return .success((true, text))
        }
        if hasFile {
            guard let rawPath = nonEmpty(params["system_prompt_file"] as? String) else {
                return .failure(AgentControlError("system_prompt_file must be a non-empty path"))
            }
            let resolvedPath = resolvePathArgument(rawPath, callerCwd: params["caller_cwd"] as? String)
            let url = URL(fileURLWithPath: resolvedPath)
            guard FileManager.default.fileExists(atPath: url.path) else {
                return .failure(AgentControlError("system_prompt_file not found: \(url.path)"))
            }
            do {
                let data = try Data(contentsOf: url)
                guard data.count <= maxSystemPromptBytes else {
                    return .failure(AgentControlError(
                        "system_prompt_file exceeds \(maxSystemPromptBytes) bytes (\(data.count) bytes)"
                    ))
                }
                guard let text = String(data: data, encoding: .utf8) else {
                    return .failure(AgentControlError("system_prompt_file must be valid UTF-8 text: \(url.path)"))
                }
                return .success((true, text))
            } catch {
                return .failure(AgentControlError("Failed to read system_prompt_file: \(error.localizedDescription)"))
            }
        }
        return .success((false, ""))
    }

    nonisolated static func defaultBotDisplayTitle(for handle: String) -> String {
        handle
            .split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == "." })
            .map { segment in
                guard let first = segment.first else { return "" }
                return first.uppercased() + segment.dropFirst()
            }
            .joined(separator: " ")
    }

    nonisolated static func buildCreatedBotProfile(
        params: [String: Any],
        existing: [VaultAgentProfile]
    ) -> Result<VaultAgentProfile, AgentControlError> {
        guard let rawName = params["name"] as? String else {
            return .failure(AgentControlError("bot name is required"))
        }
        let handle: String
        switch normalizeBotHandle(rawName) {
        case .success(let normalized):
            handle = normalized
        case .failure(let error):
            return .failure(error)
        }

        if let collision = existing.first(where: { bot in
            bot.deletedAt == nil && (bot.id.lowercased() == handle || bot.name.lowercased() == handle)
        }) {
            return .failure(AgentControlError(
                "Bot '@\(collision.name)' already exists. Use `adeck +ctl bot update \(collision.id) ...` to modify it."
            ))
        }

        let promptValue: String
        switch loadSystemPromptOverride(from: params) {
        case .success(let parsed):
            promptValue = parsed.present ? parsed.value : ""
        case .failure(let error):
            return .failure(error)
        }

        let callerCwd = params["caller_cwd"] as? String
        let title = nonEmpty(params["title"] as? String) ?? defaultBotDisplayTitle(for: handle)
        let description = (params["description"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let soul = (params["soul"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let targetID = nonEmpty(params["default_target_id"] as? String) ?? "local"
        let executor = nonEmpty(params["default_executor"] as? String)
        let model = nonEmpty(params["default_model"] as? String)
        let effort = nonEmpty(params["default_reasoning_effort"] as? String)
        let permissionMode = nonEmpty(params["default_permission_mode"] as? String)
        let workspace = nonEmpty(params["default_workspace"] as? String).map {
            resolvePathArgument($0, callerCwd: callerCwd)
        }
        let enabled = (params["enabled"] as? Bool) ?? true

        let profile = VaultAgentProfile(
            id: handle,
            name: handle,
            title: title,
            description: description,
            systemPrompt: promptValue,
            soul: soul,
            defaultTargetID: targetID,
            defaultExecutor: executor,
            defaultModel: model,
            defaultReasoningEffort: effort,
            defaultPermissionMode: permissionMode,
            defaultWorkspace: workspace,
            enabled: enabled
        )
        return .success(profile)
    }

    nonisolated static func buildUpdatedBotProfile(
        existing: VaultAgentProfile,
        params: [String: Any]
    ) -> Result<VaultAgentProfile, AgentControlError> {
        let updatableKeys: Set<String> = [
            "title",
            "description",
            "system_prompt",
            "system_prompt_file",
            "soul",
            "default_target_id",
            "default_executor",
            "default_model",
            "default_reasoning_effort",
            "default_permission_mode",
            "default_workspace",
            "enabled",
        ]
        guard params.keys.contains(where: { updatableKeys.contains($0) }) else {
            return .failure(AgentControlError(
                "No fields specified to update. Pass flags such as --title, --description, --system-prompt, --soul, --executor, --model, --workspace, --enable, or --disable."
            ))
        }

        var updated = existing
        let callerCwd = params["caller_cwd"] as? String

        if let rawTitle = params["title"] as? String {
            guard let trimmed = nonEmpty(rawTitle) else {
                return .failure(AgentControlError("title must not be empty"))
            }
            updated.title = trimmed
        }
        if let rawDescription = params["description"] as? String {
            updated.description = rawDescription.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        switch loadSystemPromptOverride(from: params) {
        case .success(let parsed):
            if parsed.present {
                updated.systemPrompt = parsed.value
            }
        case .failure(let error):
            return .failure(error)
        }
        if let rawSoul = params["soul"] as? String {
            updated.soul = rawSoul.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let rawTarget = params["default_target_id"] as? String {
            updated.defaultTargetID = nonEmpty(rawTarget) ?? "local"
        }
        if let rawExecutor = params["default_executor"] as? String {
            updated.defaultExecutor = nonEmpty(rawExecutor)
        }
        if let rawModel = params["default_model"] as? String {
            updated.defaultModel = nonEmpty(rawModel)
        }
        if let rawEffort = params["default_reasoning_effort"] as? String {
            updated.defaultReasoningEffort = nonEmpty(rawEffort)
        }
        if let rawMode = params["default_permission_mode"] as? String {
            updated.defaultPermissionMode = nonEmpty(rawMode)
        }
        if let rawWorkspace = params["default_workspace"] as? String {
            updated.defaultWorkspace = nonEmpty(rawWorkspace).map {
                resolvePathArgument($0, callerCwd: callerCwd)
            }
        }
        if let enabled = params["enabled"] as? Bool {
            if !enabled && existing.id.lowercased() == "assistant" {
                return .failure(AgentControlError("Cannot disable the built-in '@assistant' Bot."))
            }
            updated.enabled = enabled
        }
        return .success(updated)
    }

    nonisolated static func serializeBotProfile(
        _ bot: VaultAgentProfile,
        includePrompt: Bool
    ) -> [String: Any] {
        let trimmedName = bot.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let handle = trimmedName.isEmpty ? bot.id : trimmedName
        var payload: [String: Any] = [
            "id": bot.id,
            "name": handle,
            "title": bot.title,
            "description": bot.description,
            "mention": handle.contains(" ") ? "@\"\(handle)\"" : "@\(handle)",
            "enabled": bot.enabled,
            "default_target_id": bot.defaultTargetID ?? "local",
            "default_executor": bot.defaultExecutor ?? "",
            "default_model": bot.defaultModel ?? "",
            "default_reasoning_effort": bot.defaultReasoningEffort ?? "",
            "default_permission_mode": bot.defaultPermissionMode ?? "",
            "default_workspace": bot.defaultWorkspace ?? "",
            "created_at": bot.createdAt,
            "updated_at": bot.updatedAt,
        ]
        if includePrompt {
            payload["system_prompt"] = bot.systemPrompt
            payload["soul"] = bot.soul
            payload["delegation_rules"] = bot.delegationRules.map { $0.toDictionary() }
        }
        return payload
    }

    // MARK: - Bot Profile CRUD Handlers

    @MainActor
    private static func ensureDaemonForBotOperation() async -> Result<Void, AgentControlError> {
        let ready = await AdeckDaemonSupervisor.shared.ensureRunning(timeout: 5.0)
        guard ready else {
            return .failure(AgentControlError(
                "AdeckDaemon is offline or unavailable. Start AdeckDaemon in Adeck Settings > Bots first."
            ))
        }
        return .success(())
    }

    @MainActor
    static func listBots(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        let includeDisabled = (params["include_disabled"] as? Bool) == true
        let fetched = await AdeckDaemonStore.shared.refreshBotsAsync()
            .filter { ($0.enabled || includeDisabled) && $0.deletedAt == nil }
        let items = fetched.map { serializeBotProfile($0, includePrompt: false) }
        return .success(["bots": items])
    }

    @MainActor
    static func showBot(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        guard let query = nonEmpty(params["bot"] as? String) ?? nonEmpty(params["agent_id"] as? String) else {
            return .failure(AgentControlError("bot identifier is required"))
        }
        let bots = await AdeckDaemonStore.shared.refreshBotsAsync()
        switch resolveBotProfile(query, in: bots, includeDisabled: true) {
        case .success(let bot):
            return .success(["bot": serializeBotProfile(bot, includePrompt: true)])
        case .failure(let error):
            return .failure(error)
        }
    }

    @MainActor
    static func createBot(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        if case .failure(let err) = await ensureDaemonForBotOperation() {
            return .failure(err)
        }
        do {
            let existing = try await AdeckDaemonClient.shared.fetchAgents()
            let draft: VaultAgentProfile
            switch buildCreatedBotProfile(params: params, existing: existing) {
            case .success(let profile):
                draft = profile
            case .failure(let error):
                return .failure(error)
            }
            let saved = try await AdeckDaemonClient.shared.upsertAgent(draft)
            await AdeckDaemonStore.shared.refreshBotsAsync()
            return .success([
                "status": "created",
                "bot": serializeBotProfile(saved, includePrompt: true),
            ])
        } catch {
            return .failure(AgentControlError(error.localizedDescription))
        }
    }

    @MainActor
    static func updateBot(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        guard let query = nonEmpty(params["bot"] as? String) ?? nonEmpty(params["agent_id"] as? String) else {
            return .failure(AgentControlError("bot identifier is required"))
        }
        if case .failure(let err) = await ensureDaemonForBotOperation() {
            return .failure(err)
        }
        do {
            let existing = try await AdeckDaemonClient.shared.fetchAgents()
            let target: VaultAgentProfile
            switch resolveBotProfile(query, in: existing, includeDisabled: true) {
            case .success(let bot):
                target = bot
            case .failure(let error):
                return .failure(error)
            }
            let merged: VaultAgentProfile
            switch buildUpdatedBotProfile(existing: target, params: params) {
            case .success(let profile):
                merged = profile
            case .failure(let error):
                return .failure(error)
            }
            let saved = try await AdeckDaemonClient.shared.upsertAgent(merged)
            await AdeckDaemonStore.shared.refreshBotsAsync()
            return .success([
                "status": "updated",
                "bot": serializeBotProfile(saved, includePrompt: true),
            ])
        } catch {
            return .failure(AgentControlError(error.localizedDescription))
        }
    }

    @MainActor
    static func deleteBot(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        guard let query = nonEmpty(params["bot"] as? String) ?? nonEmpty(params["agent_id"] as? String) else {
            return .failure(AgentControlError("bot identifier is required"))
        }
        if case .failure(let err) = await ensureDaemonForBotOperation() {
            return .failure(err)
        }
        do {
            let existing = try await AdeckDaemonClient.shared.fetchAgents()
            let target: VaultAgentProfile
            switch resolveBotProfile(query, in: existing, includeDisabled: true) {
            case .success(let bot):
                target = bot
            case .failure(let error):
                return .failure(error)
            }
            if target.id.lowercased() == "assistant" {
                return .failure(AgentControlError("Cannot delete the built-in '@assistant' Bot."))
            }
            let deleted = try await AdeckDaemonClient.shared.deleteAgent(id: target.id)
            if deleted {
                if AdeckDaemonStore.shared.selectedBotID == target.id {
                    AdeckDaemonStore.shared.selectedBotID = "assistant"
                }
                await AdeckDaemonStore.shared.refreshBotsAsync()
                await AdeckDaemonStore.shared.refreshDaemonChannelsAsync()
                AdeckDaemonStore.shared.refreshCronJobs()
            }
            return .success([
                "status": deleted ? "deleted" : "not_found",
                "deleted": deleted,
                "id": target.id,
                "name": target.name,
            ])
        } catch {
            return .failure(AgentControlError(error.localizedDescription))
        }
    }

    // MARK: - Bot Conversation Management Handlers

    @MainActor
    static func renameBotConversation(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        guard let conversationID = nonEmpty(params["conversation_id"] as? String) else {
            return .failure(AgentControlError("conversation_id is required"))
        }
        guard let title = nonEmpty(params["title"] as? String) else {
            return .failure(AgentControlError("title must not be empty"))
        }
        do {
            let updated = try await AdeckDaemonBackend.shared.updateConversation(
                conversationID: conversationID,
                title: .some(title)
            )
            AdeckDaemonStore.shared.refreshIfViewing(conversationID: conversationID)
            AdeckDaemonStore.shared.refreshSessionsList()
            return .success([
                "status": "renamed",
                "conversation_id": updated.id,
                "bot_id": updated.effectiveBotID,
                "title": updated.title ?? title,
            ])
        } catch {
            return .failure(AgentControlError(error.localizedDescription))
        }
    }

    @MainActor
    static func deleteBotConversation(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        guard let conversationID = nonEmpty(params["conversation_id"] as? String) else {
            return .failure(AgentControlError("conversation_id is required"))
        }
        do {
            let result = try await AdeckDaemonBackend.shared.deleteConversation(conversationID: conversationID)
            if AdeckDaemonStore.shared.selectedConversationID == conversationID {
                AdeckDaemonStore.shared.selectSession(nil)
            }
            AdeckDaemonStore.shared.refreshSessionsList()
            return .success([
                "status": result.deleted ? "deleted" : "not_found",
                "deleted": result.deleted,
                "conversation_id": result.id,
            ])
        } catch {
            return .failure(AgentControlError(error.localizedDescription))
        }
    }

    // MARK: - Bot Channel & Schedule Handlers

    @MainActor
    static func listBotChannels(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        if case .failure(let err) = await ensureDaemonForBotOperation() {
            return .failure(err)
        }
        var filterBotID: String?
        if let requestedBot = nonEmpty(params["bot"] as? String) ?? nonEmpty(params["agent_id"] as? String) {
            let bots = await AdeckDaemonStore.shared.refreshBotsAsync()
            switch resolveBotProfile(requestedBot, in: bots, includeDisabled: true) {
            case .success(let resolved):
                filterBotID = resolved.id
            case .failure(let error):
                return .failure(error)
            }
        }
        do {
            var channels = try await AdeckDaemonClient.shared.fetchChannels()
            if let filterBotID {
                channels = channels.filter {
                    let effective = nonEmpty($0.agentID) ?? "assistant"
                    return effective.lowercased() == filterBotID.lowercased()
                }
            }
            let items: [[String: Any]] = channels.map { ch in
                [
                    "id": ch.id,
                    "name": ch.name,
                    "kind": ch.kind,
                    "enabled": ch.enabled,
                    "bot_id": nonEmpty(ch.agentID) ?? "",
                    "status": ch.status,
                ]
            }
            return .success(["channels": items])
        } catch {
            return .failure(AgentControlError(error.localizedDescription))
        }
    }

    @MainActor
    static func bindBotChannel(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        guard let channelID = nonEmpty(params["channel_id"] as? String) else {
            return .failure(AgentControlError("channel_id is required"))
        }
        if case .failure(let err) = await ensureDaemonForBotOperation() {
            return .failure(err)
        }
        let unbind = (params["unbind"] as? Bool) == true
        var targetBotID = ""
        if !unbind {
            guard let requestedBot = nonEmpty(params["bot"] as? String) ?? nonEmpty(params["agent_id"] as? String) else {
                return .failure(AgentControlError("Specify a target bot or pass --unbind."))
            }
            let bots = await AdeckDaemonStore.shared.refreshBotsAsync()
            switch resolveBotProfile(requestedBot, in: bots, includeDisabled: false) {
            case .success(let resolved):
                targetBotID = resolved.id
            case .failure(let error):
                return .failure(error)
            }
        }
        do {
            let updated = try await AdeckDaemonClient.shared.updateChannel(
                id: channelID,
                agentID: targetBotID
            )
            await AdeckDaemonStore.shared.refreshDaemonChannelsAsync()
            return .success([
                "status": unbind ? "unbound" : "bound",
                "channel": [
                    "id": updated.id,
                    "name": updated.name,
                    "kind": updated.kind,
                    "enabled": updated.enabled,
                    "bot_id": nonEmpty(updated.agentID) ?? "",
                    "status": updated.status,
                ],
            ])
        } catch {
            return .failure(AgentControlError(error.localizedDescription))
        }
    }

    @MainActor
    static func listBotSchedules(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        if case .failure(let err) = await ensureDaemonForBotOperation() {
            return .failure(err)
        }
        var filterBotID: String?
        if let requestedBot = nonEmpty(params["bot"] as? String) ?? nonEmpty(params["agent_id"] as? String) {
            let bots = await AdeckDaemonStore.shared.refreshBotsAsync()
            switch resolveBotProfile(requestedBot, in: bots, includeDisabled: true) {
            case .success(let resolved):
                filterBotID = resolved.id
            case .failure(let error):
                return .failure(error)
            }
        }
        do {
            let jobs = try await AdeckDaemonClient.shared.listCronJobs(agentID: filterBotID)
            let items: [[String: Any]] = jobs.map { job in
                [
                    "id": job.id,
                    "name": job.name,
                    "bot_id": job.effectiveBotID,
                    "enabled": job.enabled,
                    "schedule_kind": job.scheduleKind,
                    "cron_expr": job.cronExpr ?? "",
                    "interval_secs": job.intervalSecs,
                    "run_at": job.runAt ?? "",
                    "timezone": job.timezone,
                    "workspace_path": job.workspacePath,
                    "prompt": job.prompt,
                    "last_status": job.lastStatus ?? "",
                    "next_run_at": job.nextRunAt ?? "",
                ]
            }
            return .success(["schedules": items])
        } catch {
            return .failure(AgentControlError(error.localizedDescription))
        }
    }

    @MainActor
    static func runBotSchedule(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        guard let jobID = nonEmpty(params["job_id"] as? String) else {
            return .failure(AgentControlError("job_id is required"))
        }
        if case .failure(let err) = await ensureDaemonForBotOperation() {
            return .failure(err)
        }
        do {
            try await AdeckDaemonClient.shared.runCronJobNow(id: jobID)
            AdeckDaemonStore.shared.refreshCronJobs()
            AdeckDaemonStore.shared.refreshSessionsList()
            return .success([
                "status": "executed",
                "job_id": jobID,
            ])
        } catch {
            return .failure(AgentControlError(error.localizedDescription))
        }
    }

    @MainActor
    static func deleteBotSchedule(_ params: [String: Any]) async -> Result<[String: Any], AgentControlError> {
        guard let jobID = nonEmpty(params["job_id"] as? String) else {
            return .failure(AgentControlError("job_id is required"))
        }
        if case .failure(let err) = await ensureDaemonForBotOperation() {
            return .failure(err)
        }
        do {
            try await AdeckDaemonClient.shared.deleteCronJob(id: jobID)
            AdeckDaemonStore.shared.refreshCronJobs()
            return .success([
                "status": "deleted",
                "job_id": jobID,
            ])
        } catch {
            return .failure(AgentControlError(error.localizedDescription))
        }
    }
}
#endif
