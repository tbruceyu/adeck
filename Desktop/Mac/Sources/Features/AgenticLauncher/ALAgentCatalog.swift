import AdeckHUD
import Foundation

/// How Ask AI launches Claude Code.
enum ALClaudePermissionMode: String, CaseIterable {
    case fullAccess
    case standard

    var displayName: String {
        switch self {
        case .fullAccess: String(localized: "Full access")
        case .standard: String(localized: "Standard permissions")
        }
    }
}

/// Logical reasoning effort requested for a managed Agent run.
/// Provider adapters translate these values to verified CLI arguments.
enum ALAgentReasoningEffort: String, CaseIterable, Codable, Sendable {
    case low
    case medium
    case high
    case xhigh
    case max
}

enum ALAgentManagedLaunchError: Error, Equatable {
    case unsupportedReasoningEffort
    case reasoningEffortRequiresModel
}

/// A model choice offered for an agent.
struct ALAgentModel: Identifiable, Hashable {
    /// The value passed to the CLI's model flag. Empty means "pass no flag", so
    /// the CLI keeps whatever the user configured for it.
    let id: String
    let displayName: String

    var usesCLIDefault: Bool { id.isEmpty }

    static let cliDefault = ALAgentModel(
        id: "",
        displayName: String(localized: "Default (agent setting)"))

    static func custom(_ id: String) -> ALAgentModel {
        ALAgentModel(id: id, displayName: id)
    }
}

/// A CLI coding agent installed on the system that "Ask AI" can drive headlessly.
///
/// Every recipe in `arguments(prompt:model:resumeSessionID:)` was verified against
/// the real CLI. The flags called out in comments there are load-bearing: without
/// them the agent either refuses to start or stops to ask the user something,
/// which would hang a turn that has no terminal attached.
struct ALAgent: Identifiable, Hashable {
    enum Kind: String, Hashable, CaseIterable {
        case claude, codex, cursor, traeCli, agy, gemini, openCode
    }

    /// The shape of an agent's stdout, which decides how a turn is parsed.
    enum Transcript: Hashable {
        /// One JSON object per line with assistant text under
        /// `message.content[].text`. Claude Code's `--output-format stream-json`;
        /// `cursor-agent` emits the same shape.
        case claudeStreamJSON
        /// Codex's `exec --json`: assistant text arrives as completed items.
        case codexJSONL
        /// OpenCode's `run --format json`: assistant text under `part.text`.
        case openCodeJSONL
        /// Antigravity (`agy`) `--output-format stream-json`: NDJSON events
        /// (`init`, `step_update`, `result`) keyed by `event`.
        case agyStreamJSON
        /// No structured output at all; stdout is the reply.
        case plainText
    }

    let kind: Kind
    let displayName: String
    /// Executables to look for, in preference order.
    let binaryNames: [String]
    /// Curated models, always led by `ALAgentModel.cliDefault`.
    let models: [ALAgentModel]

    var id: String { kind.rawValue }

    var transcript: Transcript {
        switch kind {
        case .claude, .cursor: return .claudeStreamJSON
        case .codex, .traeCli: return .codexJSONL
        case .openCode: return .openCodeJSONL
        case .agy: return .agyStreamJSON
        case .gemini: return .plainText
        }
    }

    /// Whether a follow-up turn can continue the agent's own session, which is
    /// what keeps multi-turn "Ask AI" conversations coherent.
    var supportsResume: Bool {
        switch kind {
        case .claude, .codex, .cursor, .traeCli, .agy, .openCode: return true
        case .gemini: return false
        }
    }

    var supportedReasoningEfforts: Set<ALAgentReasoningEffort> {
        switch kind {
        case .claude, .agy:
            return Set(ALAgentReasoningEffort.allCases)
        case .codex, .traeCli, .cursor:
            return [.low, .medium, .high, .xhigh]
        case .openCode, .gemini:
            return []
        }
    }

    func supports(reasoningEffort: ALAgentReasoningEffort, model: String?) -> Bool {
        guard supportedReasoningEfforts.contains(reasoningEffort) else { return false }
        if kind == .cursor {
            return model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
        return true
    }

    /// The full argument list for one headless turn.
    ///
    /// - Parameters:
    ///   - prompt: the user's text.
    ///   - model: model id; nil or empty leaves the CLI on its own default.
    ///   - resumeSessionID: a session id captured from an earlier turn, so a
    ///     follow-up continues that conversation instead of starting over.
    func arguments(
        prompt: String,
        model: String?,
        resumeSessionID: String?,
        claudePermissionMode: ALClaudePermissionMode = .standard
    ) -> [String] {
        let model = (model?.isEmpty ?? true) ? nil : model
        let resume = supportsResume ? resumeSessionID : nil

        switch kind {
        case .claude:
            // `--verbose` is mandatory: `claude -p` refuses `stream-json` without it.
            var args = ["-p", "--output-format", "stream-json", "--verbose"]
            if claudePermissionMode == .fullAccess {
                args.append("--dangerously-skip-permissions")
            }
            if let resume { args += ["--resume", resume] }
            if let model { args += ["--model", model] }
            args.append(prompt)
            return args

        case .codex, .traeCli:
            // TraeCli is a Codex fork: same subcommands, same flags, and the same
            // JSONL events, so one recipe covers both.
            //
            // `--sandbox` belongs on `exec` and MUST precede `resume`: both `codex exec resume`
            // and `traecli exec resume` reject `--sandbox` after the `resume` subcommand.
            // `--skip-git-repo-check` keeps non-repo directories usable. Standard
            // unattended runs stay `read-only`, while explicit `.fullAccess`
            // (autonomous AdeckDaemon delegation) enables `workspace-write`.
            let sandboxMode = claudePermissionMode == .fullAccess ? "workspace-write" : "read-only"
            var args = ["exec", "--sandbox", sandboxMode]
            if let resume { args += ["resume", resume] }
            args += ["--json", "--skip-git-repo-check"]
            if let model { args += ["--model", model] }
            args.append(prompt)
            return args

        case .cursor:
            // Without `--trust` the CLI stops to ask whether the directory is
            // trusted and never produces output.
            var args = ["-p", "--output-format", "stream-json", "--trust"]
            if let resume { args += ["--resume", resume] }
            if let model { args += ["--model", model] }
            args.append(prompt)
            return args

        case .openCode:
            var args = ["run", "--format", "json"]
            if let resume { args += ["--session", resume] }
            if let model { args += ["--model", model] }
            args.append(prompt)
            return args

        case .agy:
            // `-p` takes the prompt as its value in `agy`, so `--output-format`
            // and other flags must precede `-p <prompt>`.
            var args = ["--output-format", "stream-json"]
            if claudePermissionMode == .fullAccess {
                args.append("--dangerously-skip-permissions")
            }
            if let resume { args += ["--resume", resume] }
            if let model { args += ["--model", model] }
            args += ["-p", prompt]
            return args

        case .gemini:
            // The prompt is the value of `-p` here, so it can't simply trail.
            var args: [String] = []
            if let model { args += ["-m", model] }
            args += ["-p", prompt]
            return args
        }
    }

    func interactiveArguments(
        model: String?,
        resumeSessionID: String? = nil,
        executionMode: ChannelAgentExecutionMode? = nil,
        trustedWorkspace: String? = nil
    ) -> [String] {
        interactiveArgumentsBase(
            model: model,
            resumeSessionID: resumeSessionID,
            executionMode: executionMode,
            trustedWorkspace: trustedWorkspace
        )
    }

    /// Builds a managed-worker launch only after validating that the selected
    /// provider can faithfully represent the requested reasoning effort.
    func managedInteractiveArguments(
        model: String?,
        resumeSessionID: String? = nil,
        executionMode: ChannelAgentExecutionMode? = nil,
        reasoningEffort: ALAgentReasoningEffort?,
        trustedWorkspace: String? = nil
    ) throws -> [String] {
        var resolvedModel = model
        if let reasoningEffort {
            guard supports(reasoningEffort: reasoningEffort, model: model) else {
                if kind == .cursor,
                   model?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
                    throw ALAgentManagedLaunchError.reasoningEffortRequiresModel
                }
                throw ALAgentManagedLaunchError.unsupportedReasoningEffort
            }
            if kind == .cursor, let model {
                resolvedModel = Self.cursorModel(model, reasoningEffort: reasoningEffort)
            } else if kind == .agy, let model {
                let normalized = Self.agyModelAndEffort(from: model)
                if !normalized.modelID.isEmpty {
                    resolvedModel = normalized.modelID
                }
            }
        }

        var args = interactiveArgumentsBase(
            model: resolvedModel,
            resumeSessionID: resumeSessionID,
            executionMode: executionMode,
            trustedWorkspace: trustedWorkspace
        )
        if let reasoningEffort {
            switch kind {
            case .claude, .agy:
                args += ["--effort", reasoningEffort.rawValue]
            case .codex, .traeCli:
                args += ["-c", "model_reasoning_effort=\"\(reasoningEffort.rawValue)\""]
            case .cursor:
                break // Encoded in the parameterized model string above.
            case .openCode, .gemini:
                throw ALAgentManagedLaunchError.unsupportedReasoningEffort
            }
        }
        return args
    }

    private func interactiveArgumentsBase(
        model: String?,
        resumeSessionID: String?,
        executionMode: ChannelAgentExecutionMode?,
        trustedWorkspace: String?
    ) -> [String] {
        var args = executionMode.map(executionArguments) ?? []
        if kind == .cursor {
            // Without `--trust` the interactive TUI stops on its Workspace
            // Trust screen and never reaches an input state. Other kinds are
            // pre-trusted via their config files at launch instead.
            args.append("--trust")
        }
        if kind == .traeCli,
           let trustedWorkspace = trustedWorkspace.map(ALAgentCatalog.canonicalWorkspacePath),
           let quotedWorkspace = ALAgentCatalog.tomlQuotedString(trustedWorkspace) {
            // A remote launch cannot answer Trae's interactive folder-access prompt.
            // Pin Trae's working root and trust lookup to the same canonical path.
            args += [
                "--cd", trustedWorkspace,
                "-c", "projects.\(quotedWorkspace).trust_level=\"trusted\"",
            ]
        }
        if let resumeSessionID, supportsResume {
            switch kind {
            case .claude, .cursor, .agy:
                args += ["--resume", resumeSessionID]
            case .codex, .traeCli:
                // An explicit ID resumes non-interactive sessions without
                // requiring the newer picker-only include flag.
                args += ["resume", resumeSessionID]
            case .openCode:
                args += ["--session", resumeSessionID]
            case .gemini:
                break
            }
        }
        if let model, !model.isEmpty {
            switch kind {
            case .claude, .codex, .cursor, .traeCli, .agy, .openCode:
                args += ["--model", model]
            case .gemini:
                args += ["-m", model]
            }
        }
        return args
    }

    /// Returns the CLI flags that configure reasoning effort for headless runs,
    /// when supported by this agent. Cursor encodes effort inside the model ID
    /// via `cursorModel(_:reasoningEffort:)`.
    func headlessReasoningEffortArguments(for reasoningEffort: ALAgentReasoningEffort?) -> [String] {
        guard let reasoningEffort, supportedReasoningEfforts.contains(reasoningEffort) else {
            return []
        }
        switch kind {
        case .claude, .agy:
            return ["--effort", reasoningEffort.rawValue]
        case .codex, .traeCli:
            return ["-c", "model_reasoning_effort=\"\(reasoningEffort.rawValue)\""]
        case .cursor, .openCode, .gemini:
            return []
        }
    }

    static func agyModelAndEffort(from rawModel: String) -> (modelID: String, effort: ALAgentReasoningEffort?) {
        let trimmed = rawModel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("", nil) }

        let lower = trimmed.lowercased()
        if lower == "orchestrator (neon)" || lower == "gemini-pro-orchestrator-neon" {
            return ("gemini-pro-orchestrator-neon", nil)
        }
        if lower == "orchestrator (carbon)" || lower == "gemini-pro-orchestrator" {
            return ("gemini-pro-orchestrator", nil)
        }

        var baseCandidate = trimmed
        var parsedEffort: ALAgentReasoningEffort?
        if let openIdx = trimmed.lastIndex(of: "("), trimmed.hasSuffix(")") {
            let inner = String(trimmed[trimmed.index(after: openIdx)..<trimmed.index(before: trimmed.endIndex)])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let eff = ALAgentReasoningEffort(rawValue: inner.lowercased()) {
                baseCandidate = String(trimmed[..<openIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                parsedEffort = eff
            }
        }

        let baseLower = baseCandidate.lowercased()
        switch baseLower {
        case "gemini neon", "gemini 4 neon":
            return ("gemini-4-neon", parsedEffort)
        case "gemini carbon", "gemini 4 carbon":
            return ("gemini-4-carbon", parsedEffort)
        case "gemini helium":
            return ("gemini-helium", parsedEffort)
        case "gemini hydrogen", "gemini 4 hydrogen":
            return ("gemini-4-hydrogen", parsedEffort)
        case "claude opus 5.5":
            return ("claude-opus-5-5", parsedEffort)
        case "claude sonnet 5.5":
            return ("claude-sonnet-5-5", parsedEffort)
        default:
            break
        }

        let knownBases = [
            "gemini-4-neon",
            "gemini-4-carbon",
            "gemini-helium",
            "gemini-4-hydrogen",
            "claude-opus-5-5",
            "claude-sonnet-5-5",
        ]
        for base in knownBases {
            if baseLower == base {
                return (base, parsedEffort)
            }
            if baseLower.hasPrefix("\(base)-") {
                let suffix = String(baseLower.dropFirst(base.count + 1))
                if let eff = ALAgentReasoningEffort(rawValue: suffix) {
                    return (base, parsedEffort ?? eff)
                }
            }
        }
        return (baseCandidate, parsedEffort)
    }

    static func cursorModel(
        _ model: String,
        reasoningEffort: ALAgentReasoningEffort
    ) -> String {
        guard let opening = model.lastIndex(of: "["), model.hasSuffix("]") else {
            return "\(model)[effort=\(reasoningEffort.rawValue)]"
        }
        let prefix = model[..<opening]
        let contentStart = model.index(after: opening)
        let contentEnd = model.index(before: model.endIndex)
        let options = model[contentStart..<contentEnd]
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.hasPrefix("effort=") }
        let updated = (options + ["effort=\(reasoningEffort.rawValue)"]).joined(separator: ",")
        return "\(prefix)[\(updated)]"
    }

    private func executionArguments(for mode: ChannelAgentExecutionMode) -> [String] {
        switch (kind, mode) {
        case (.claude, .managed):
            return ["--permission-mode", "dontAsk"]
        case (.codex, .managed), (.traeCli, .managed):
            return ["--sandbox", "workspace-write", "--ask-for-approval", "never"]
        case (.cursor, .managed):
            return ["--force", "--sandbox", "enabled"]
        case (.openCode, .managed):
            return ["--agent", "build"]
        case (.gemini, .managed):
            return ["--approval-mode", "auto_edit"]
        case (.agy, .managed):
            return ["--mode", "accept-edits"]
        case (.claude, .autonomous):
            return ["--dangerously-skip-permissions"]
        case (.claude, .plan):
            return ["--permission-mode", "plan"]
        case (.claude, .chat):
            return ["--permission-mode", "manual", "--permission-prompts", "none", "--tools", ""]
        case (.codex, .autonomous), (.traeCli, .autonomous):
            return [
                "--dangerously-bypass-approvals-and-sandbox",
                "--dangerously-bypass-hook-trust",
            ]
        case (.codex, .plan), (.codex, .chat), (.traeCli, .plan), (.traeCli, .chat):
            return ["--sandbox", "read-only", "--ask-for-approval", "never"]
        case (.cursor, .autonomous):
            return ["--yolo"]
        case (.cursor, .plan):
            return ["--mode", "plan"]
        case (.cursor, .chat):
            return ["--mode", "ask"]
        case (.openCode, .autonomous):
            return ["--agent", "build"]
        case (.openCode, .plan), (.openCode, .chat):
            return ["--agent", "plan"]
        case (.gemini, .autonomous):
            return ["--approval-mode", "yolo"]
        case (.gemini, .plan), (.gemini, .chat):
            return ["--approval-mode", "plan"]
        case (.agy, .autonomous):
            return ["--dangerously-skip-permissions"]
        case (.agy, .plan), (.agy, .chat):
            return ["--mode", "plan"]
        }
    }
}

/// The agents "Ask AI" knows how to drive, and where to find them on disk.
enum ALAgentCatalog {
    static let all: [ALAgent] = [claude, codex, cursor, traeCli, agy, openCode, gemini]

    static let claude = ALAgent(
        kind: .claude,
        displayName: "Claude Code",
        binaryNames: ["claude"],
        models: [
            .cliDefault,
            // Aliases rather than pinned names: Claude resolves them to the
            // current model, so this list can't go stale.
            ALAgentModel(id: "sonnet", displayName: "Sonnet"),
            ALAgentModel(id: "opus", displayName: "Opus"),
            ALAgentModel(id: "haiku", displayName: "Haiku"),
        ])

    static let codex = ALAgent(
        kind: .codex,
        displayName: "Codex",
        binaryNames: ["codex"],
        // Codex has no stable model aliases and no way to list models, so the
        // default (from `~/.codex/config.toml`) plus a remembered custom entry
        // is all we can offer honestly.
        models: [.cliDefault])

    static let cursor = ALAgent(
        kind: .cursor,
        displayName: "Cursor",
        binaryNames: ["cursor-agent"],
        models: [
            .cliDefault,
            ALAgentModel(id: "auto", displayName: "Auto"),
            ALAgentModel(id: "composer-2.5", displayName: "Composer 2.5"),
            ALAgentModel(id: "claude-sonnet-5-thinking", displayName: "Claude Sonnet 5 Thinking"),
            ALAgentModel(id: "claude-opus-5-thinking", displayName: "Claude Opus 5 Thinking"),
            ALAgentModel(id: "gpt-5.2", displayName: "GPT-5.2"),
        ])

    static let traeCli = ALAgent(
        kind: .traeCli,
        displayName: "TraeCli",
        // Deliberately not `trae`: on a machine with the Trae IDE installed that
        // name is the IDE's launcher script, not the agent CLI. `traex` is the
        // name the rest of the app already resumes sessions with.
        binaryNames: ["traex", "traecli", "trae-cli", "trae-agent"],
        models: [
            .cliDefault,
            ALAgentModel(id: "Seed-2.1-Pro", displayName: "Seed 2.1 Pro"),
            ALAgentModel(id: "Seed-2.1-Turbo", displayName: "Seed 2.1 Turbo"),
            ALAgentModel(id: "GPT-5.6-Sol", displayName: "GPT-5.6 Sol"),
            ALAgentModel(id: "DeepSeek-V4-Pro", displayName: "DeepSeek V4 Pro"),
            ALAgentModel(id: "Gemini-3.1-Pro-Preview", displayName: "Gemini 3.1 Pro"),
        ])

    static let openCode = ALAgent(
        kind: .openCode,
        displayName: "OpenCode",
        binaryNames: ["opencode"],
        // OpenCode models are `provider/model` and depend on the user's own
        // configured providers, so only the default is safe to hardcode.
        models: [.cliDefault])

    static let gemini = ALAgent(
        kind: .gemini,
        displayName: "Gemini CLI",
        binaryNames: ["gemini"],
        models: [
            .cliDefault,
            ALAgentModel(id: "gemini-2.5-pro", displayName: "Gemini 2.5 Pro"),
            ALAgentModel(id: "gemini-2.5-flash", displayName: "Gemini 2.5 Flash"),
        ])

    static let agy = ALAgent(
        kind: .agy,
        displayName: "Antigravity",
        binaryNames: ["agy"],
        models: [
            .cliDefault,
            ALAgentModel(id: "gemini-4-neon", displayName: "Gemini 4 Neon"),
            ALAgentModel(id: "gemini-4-carbon", displayName: "Gemini 4 Carbon"),
            ALAgentModel(id: "gemini-helium", displayName: "Gemini Helium"),
            ALAgentModel(id: "gemini-4-hydrogen", displayName: "Gemini 4 Hydrogen"),
            ALAgentModel(id: "claude-opus-5-5", displayName: "Claude Opus 5.5"),
            ALAgentModel(id: "claude-sonnet-5-5", displayName: "Claude Sonnet 5.5"),
            ALAgentModel(id: "gemini-pro-orchestrator-neon", displayName: "Orchestrator (Neon)"),
            ALAgentModel(id: "gemini-pro-orchestrator", displayName: "Orchestrator (Carbon)"),
        ])

    static func agent(id: String) -> ALAgent? {
        all.first { $0.id == id }
    }

    static func canonicalWorkspacePath(_ path: String) -> String {
        URL(fileURLWithPath: path)
            .standardizedFileURL
            .resolvingSymlinksInPath()
            .path
    }

    static func tomlQuotedString(_ value: String) -> String? {
        guard let encoded = try? JSONEncoder().encode(value),
              let quoted = String(data: encoded, encoding: .utf8) else { return nil }
        // JSON permits escaped slashes (`\/`), but TOML basic strings do not.
        return quoted.replacingOccurrences(of: "\\/", with: "/")
    }

    static func persistClaudeWorkspaceTrust(
        _ workspace: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) throws {
        let home = environment["HOME"].flatMap { $0.isEmpty ? nil : $0 } ?? NSHomeDirectory()
        let configURL = URL(fileURLWithPath: home, isDirectory: true)
            .appendingPathComponent(".claude.json")
        let current: Data
        if fileManager.fileExists(atPath: configURL.path) {
            current = try Data(contentsOf: configURL)
        } else {
            current = Data("{}".utf8)
        }
        let updated = try claudeConfigTrusting(workspace: workspace, in: current)
        guard updated != current else { return }
        try updated.write(to: configURL, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
    }

    static func claudeConfigTrusting(workspace: String, in config: Data) throws -> Data {
        guard var root = try JSONSerialization.jsonObject(with: config) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let canonical = canonicalWorkspacePath(workspace)
        var projects = root["projects"] as? [String: Any] ?? [:]
        var project = projects[canonical] as? [String: Any] ?? [:]
        if project["hasTrustDialogAccepted"] as? Bool == true { return config }
        project["hasTrustDialogAccepted"] = true
        projects[canonical] = project
        root["projects"] = projects

        var updated = try JSONSerialization.data(
            withJSONObject: root,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        )
        updated.append(0x0A)
        return updated
    }

    static func persistTraeWorkspaceTrust(
        _ workspace: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) throws {
        try persistWorkspaceTrust(
            workspace,
            homeEnvironmentKey: "TRAE_HOME",
            defaultDirectoryName: ".trae",
            configFilename: "traecli.toml",
            environment: environment,
            fileManager: fileManager
        )
    }

    static func persistCodexWorkspaceTrust(
        _ workspace: String,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fileManager: FileManager = .default
    ) throws {
        try persistWorkspaceTrust(
            workspace,
            homeEnvironmentKey: "CODEX_HOME",
            defaultDirectoryName: ".codex",
            configFilename: "config.toml",
            environment: environment,
            fileManager: fileManager
        )
    }

    private static func persistWorkspaceTrust(
        _ workspace: String,
        homeEnvironmentKey: String,
        defaultDirectoryName: String,
        configFilename: String,
        environment: [String: String],
        fileManager: FileManager
    ) throws {
        let home = environment[homeEnvironmentKey].flatMap { $0.isEmpty ? nil : $0 }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(defaultDirectoryName)
        let expandedHome = (home as NSString).expandingTildeInPath
        let directory = URL(fileURLWithPath: expandedHome, isDirectory: true)
        let configURL = directory.appendingPathComponent(configFilename)

        try fileManager.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let current: String
        if fileManager.fileExists(atPath: configURL.path) {
            current = try String(contentsOf: configURL, encoding: .utf8)
        } else {
            current = ""
        }
        let updated = configTrusting(workspace: workspace, in: current)
        guard updated != current else { return }
        try updated.write(to: configURL, atomically: true, encoding: .utf8)
        try fileManager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
    }

    static func configTrusting(workspace: String, in config: String) -> String {
        let canonical = canonicalWorkspacePath(workspace)
        guard let quoted = tomlQuotedString(canonical) else { return config }
        let header = "[projects.\(quoted)]"
        var lines = config.components(separatedBy: "\n")

        if let sectionStart = lines.firstIndex(where: {
            $0.trimmingCharacters(in: .whitespacesAndNewlines) == header
        }) {
            let sectionEnd = lines[(sectionStart + 1)...].firstIndex(where: {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[")
            }) ?? lines.endIndex
            if let trustLine = lines[(sectionStart + 1)..<sectionEnd].firstIndex(where: { line in
                let key = line.split(separator: "=", maxSplits: 1).first?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return key == "trust_level"
            }) {
                let indentation = lines[trustLine].prefix { $0 == " " || $0 == "\t" }
                lines[trustLine] = "\(indentation)trust_level = \"trusted\""
            } else {
                lines.insert("trust_level = \"trusted\"", at: sectionStart + 1)
            }
            return lines.joined(separator: "\n")
        }

        var updated = config
        if !updated.isEmpty && !updated.hasSuffix("\n") { updated.append("\n") }
        if !updated.isEmpty && !updated.hasSuffix("\n\n") { updated.append("\n") }
        updated += "\(header)\ntrust_level = \"trusted\"\n"
        return updated
    }

    // MARK: - Locating binaries

    /// Absolute path to an agent's executable, or nil when it isn't installed.
    static func resolveBinary(_ agent: ALAgent) -> String? {
        for name in agent.binaryNames {
            if name.contains("/") {
                if FileManager.default.isExecutableFile(atPath: name) { return name }
                continue
            }
            for directory in searchDirectories {
                let candidate = (directory as NSString).appendingPathComponent(name)
                if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
            }
        }
        return nil
    }

    static func isInstalled(_ agent: ALAgent) -> Bool {
        resolveBinary(agent) != nil
    }

    /// Agents that are actually installed, in catalog order.
    private static let installedCacheLock = NSLock()
    private static var cachedInstalledAgents: [ALAgent]?
    private static var cachedInstalledAt: Date = .distantPast
    private static let installedCacheTTL: TimeInterval = 30

    static func installed() -> [ALAgent] {
        installedCacheLock.lock()
        if let cached = cachedInstalledAgents,
           Date().timeIntervalSince(cachedInstalledAt) < installedCacheTTL {
            installedCacheLock.unlock()
            return cached
        }
        installedCacheLock.unlock()

        let resolved = all.filter(isInstalled)
        installedCacheLock.lock()
        cachedInstalledAgents = resolved
        cachedInstalledAt = Date()
        installedCacheLock.unlock()
        return resolved
    }

    static func invalidateInstalledCache() {
        installedCacheLock.lock()
        cachedInstalledAgents = nil
        cachedInstalledAt = .distantPast
        installedCacheLock.unlock()
    }

    /// Directories searched for agent executables.
    ///
    /// A GUI app launched from Finder inherits a bare `PATH` (`/usr/bin:/bin:…`),
    /// which is never where these CLIs live, so the inherited `PATH` is only a
    /// starting point and the usual per-user install prefixes are appended.
    static let searchDirectories: [String] = {
        var seen: Set<String> = []
        var result: [String] = []

        func add(_ directory: String) {
            guard !directory.isEmpty else { return }
            let expanded = (directory as NSString).expandingTildeInPath
            guard seen.insert(expanded).inserted else { return }
            result.append(expanded)
        }

        for directory in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") {
            add(String(directory))
        }

        let home = NSHomeDirectory()
        for directory in [
            "\(home)/.local/bin",
            "\(home)/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.bun/bin",
            "\(home)/.deno/bin",
            "\(home)/.cargo/bin",
            "\(home)/.volta/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.yarn/bin",
            "\(home)/.opencode/bin",
            "/usr/bin",
            "/bin",
        ] {
            add(directory)
        }

        // Node installed through nvm lives under a version directory, and many of
        // these agents ship as npm packages.
        let nvm = "\(home)/.nvm/versions/node"
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvm) {
            for version in versions.sorted().reversed() {
                add("\(nvm)/\(version)/bin")
            }
        }

        return result
    }()

    /// Environment for a spawned agent: the app's own, with `PATH` widened to
    /// everything we search, so tools the agent shells out to also resolve.
    static func childEnvironment() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = searchDirectories.joined(separator: ":")
        // These CLIs render boxes and spinners when they think a human is
        // watching, which would end up inside the transcript.
        env["NO_COLOR"] = "1"
        env["TERM"] = "dumb"
        return env
    }
}

/// The agent and model "Ask AI" runs, remembered across launches.
///
/// The model is stored per agent so switching back and forth doesn't lose the
/// choice, and any model typed into "Custom…" is remembered alongside the
/// curated ones — which is what keeps the short curated lists workable.
@MainActor
final class ALAgentSelection: ObservableObject {
    static let shared = ALAgentSelection()

    private static let agentKey = "AgenticLauncher.askAI.agent"
    private static let modelsKey = "AgenticLauncher.askAI.models"
    private static let customModelsKey = "AgenticLauncher.askAI.customModels"
    private static let claudePermissionModeKey = "AgenticLauncher.askAI.claudePermissionMode"

    private let defaults: UserDefaults

    @Published private(set) var agentID: String
    @Published private(set) var modelsByAgent: [String: String]
    @Published private(set) var customModelsByAgent: [String: [String]]
    @Published private(set) var claudePermissionMode: ALClaudePermissionMode

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.agentID = defaults.string(forKey: Self.agentKey) ?? ""
        self.modelsByAgent = defaults.dictionary(forKey: Self.modelsKey) as? [String: String] ?? [:]
        self.customModelsByAgent =
            defaults.dictionary(forKey: Self.customModelsKey) as? [String: [String]] ?? [:]
        self.claudePermissionMode = defaults.string(forKey: Self.claudePermissionModeKey)
            .flatMap(ALClaudePermissionMode.init(rawValue:)) ?? .fullAccess
    }

    /// The chosen agent, falling back to the first installed one so a fresh
    /// install (or an agent the user has since removed) still works.
    var agent: ALAgent? {
        if let stored = ALAgentCatalog.agent(id: agentID), ALAgentCatalog.isInstalled(stored) {
            return stored
        }
        return ALAgentCatalog.installed().first
    }

    /// The model for the given agent, or for the active one.
    func model(for agent: ALAgent) -> String {
        modelsByAgent[agent.id] ?? ""
    }

    var model: String {
        guard let agent else { return "" }
        return model(for: agent)
    }

    /// Curated models for an agent plus any custom ones the user has typed.
    func models(for agent: ALAgent) -> [ALAgentModel] {
        let curated = agent.models
        let known = Set(curated.map(\.id))
        let custom = (customModelsByAgent[agent.id] ?? [])
            .filter { !known.contains($0) }
            .map(ALAgentModel.custom)
        return curated + custom
    }

    func selectAgent(_ agent: ALAgent) {
        guard agentID != agent.id else { return }
        agentID = agent.id
        defaults.set(agent.id, forKey: Self.agentKey)
    }

    func selectModel(_ modelID: String, for agent: ALAgent) {
        let trimmed = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, !agent.models.contains(where: { $0.id == trimmed }) {
            rememberCustomModel(trimmed, for: agent)
        }
        guard modelsByAgent[agent.id] != trimmed else { return }
        modelsByAgent[agent.id] = trimmed
        defaults.set(modelsByAgent, forKey: Self.modelsKey)
    }

    func selectClaudePermissionMode(_ mode: ALClaudePermissionMode) {
        guard claudePermissionMode != mode else { return }
        claudePermissionMode = mode
        defaults.set(mode.rawValue, forKey: Self.claudePermissionModeKey)
    }

    /// Drop a remembered custom model. Curated models can't be removed.
    func forgetCustomModel(_ modelID: String, for agent: ALAgent) {
        var custom = customModelsByAgent[agent.id] ?? []
        guard let index = custom.firstIndex(of: modelID) else { return }
        custom.remove(at: index)
        customModelsByAgent[agent.id] = custom
        defaults.set(customModelsByAgent, forKey: Self.customModelsKey)
        if modelsByAgent[agent.id] == modelID {
            selectModel("", for: agent)
        }
    }

    private func rememberCustomModel(_ modelID: String, for agent: ALAgent) {
        var custom = customModelsByAgent[agent.id] ?? []
        guard !custom.contains(modelID) else { return }
        custom.append(modelID)
        // A handful is plenty; older entries stop being useful.
        if custom.count > 8 { custom.removeFirst(custom.count - 8) }
        customModelsByAgent[agent.id] = custom
        defaults.set(customModelsByAgent, forKey: Self.customModelsKey)
    }

    /// Label for the active agent and an explicitly selected model.
    var summary: String {
        guard let agent else { return String(localized: "No agent installed") }
        let modelID = model(for: agent)
        guard !modelID.isEmpty else { return agent.displayName }
        let name = models(for: agent).first { $0.id == modelID }?.displayName ?? modelID
        return "\(agent.displayName) · \(name)"
    }

    /// Label that always includes both the agent and model, including the CLI default.
    var detailedSummary: String {
        guard let agent else { return String(localized: "No agent installed") }
        let modelID = model(for: agent)
        let name = modelID.isEmpty
            ? ALAgentModel.cliDefault.displayName
            : (models(for: agent).first { $0.id == modelID }?.displayName ?? modelID)
        return "\(agent.displayName) · \(name)"
    }
}
