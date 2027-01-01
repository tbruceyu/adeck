import AdeckCore
import Foundation

/// JSON-backed definition of an agent integration. The static/default file is
/// `AgentCapabilities.json`; users can override it with
/// `AGENT_TTY_AGENT_CONFIG` or `~/.agent-tty/agents.json`.
struct AgentCapability: Codable {
    struct Detection: Codable {
        var tokens: [String]
        /// Template to resume a *specific* recorded session. `{{sessionId}}` is
        /// substituted with the session's id. Powers the sidebar's "Resume in
        /// Terminal" action, which types this command in a new tab without
        /// running it. Nil when the CLI can't resume a session by id.
        var resumeSessionCommand: String?
        /// Template to fork a recorded session into a new independent thread.
        /// `{{sessionId}}` is substituted with the session's id. Powers the tab
        /// menu's "Fork Session" action, which types this command in a new tab
        /// without running it. Nil when the CLI can't fork a session by id.
        var forkSessionCommand: String?
    }

    struct Adapter: Codable {
        struct Mapping: Codable {
            var kind: String
            var names: [String]
            var activity: String?
            var titleFromPrompt: Bool?
            var summarizeTool: Bool?
            var matchField: String?
            var matchValues: [String]?
        }

        var eventNameFields: [String]
        var sessionIdFields: [String]
        var cwdFields: [String]
        var workspaceRootsFields: [String]?
        var transcriptPathFields: [String]?
        var promptFields: [String]?
        var toolNameFields: [String]?
        var toolInputFields: [String]?
        var mappings: [Mapping]
    }

    struct Hooks: Codable {
        struct Installer: Codable {
            var type: String
            var configPath: String
            var objectPath: [String]?
            var plainEvents: [String]?
            var matcherEvents: [String]?
            var events: [String]?
            var commandStyle: String?
            var version: Int?
            var beginMarker: String?
            var endMarker: String?
            var tomlBlockTemplate: String?
        }

        var presentPath: String?
        var presentCommands: [String]?
        var installer: Installer
    }

    struct Resources: Codable {
        struct Pattern: Codable {
            var path: String?
            var glob: String?
            var scope: String?
            var kind: String?
        }

        var skills: [Pattern]?
        var rules: [Pattern]?
        var memory: [Pattern]?
        var commands: [Pattern]?
        var plugins: [Pattern]?
    }

    struct CLIContract: Codable, Equatable {
        /// Prompt passing mode in non-interactive runs:
        /// `"positional"`, `"flag"` (`<promptFlag> <prompt>`), or `"flag_equals"` (`<promptFlag>=<prompt>`).
        var promptMode: String
        /// Flag that consumes the prompt when `promptMode` is `"flag"` or `"flag_equals"`.
        var promptFlag: String?
        /// Whether `--` must precede positional prompts so dash-prefixed prompts are not parsed as options.
        var promptSeparator: Bool?
        /// Flag used to select a model (e.g. `"--model"`, `"-m"`).
        var modelFlag: String?
        /// Resume syntax in headless runs: `"flag"` or `"subcommand_after_first"`.
        var resumeStyle: String?
        /// Resume flag or subcommand token (e.g. `"--resume"`, `"--session"`, `"resume"`).
        var resumeFlag: String?
        /// Non-interactive flags that must always be supplied (e.g. `"--trust"`, `"--skip-git-repo-check"`).
        var requiredHeadlessFlags: [String]?
        /// Structured stdout format for AdeckDaemon Coordinator turns.
        var coordinatorOutputFormat: String?
        /// Environment variable used for AdeckDaemon RuntimeHome isolation.
        var runtimeHomeEnv: String?
    }

    struct DriverCapabilities: Codable, Equatable {
        var headless: Bool
        var tmux: Bool
        var resume: Bool
        var streamingDeltas: Bool
        var toolActivities: Bool
        var thinking: Bool
        var usage: Bool
        var subagent: Bool
        var transcriptParsing: Bool
    }

    struct SlashCommandSpec: Codable, Hashable, Sendable {
        var name: String
        var description: String
        var insertsSpace: Bool

        init(name: String, description: String, insertsSpace: Bool = true) {
            self.name = name
            self.description = description
            self.insertsSpace = insertsSpace
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            name = try c.decode(String.self, forKey: .name)
            description = try c.decodeIfPresent(String.self, forKey: .description) ?? ""
            insertsSpace = try c.decodeIfPresent(Bool.self, forKey: .insertsSpace) ?? true
        }
    }

    var id: String
    var displayName: String
    var color: String?
    var detection: Detection?
    var cliContract: CLIContract?
    var driverCapabilities: DriverCapabilities?
    var adapter: Adapter
    var hooks: Hooks?
    var resources: Resources?
    var interactiveInput: AgentInteractiveInputPolicy?
    var builtInSlashCommands: [SlashCommandSpec]?
}

private struct AgentCapabilityDocument: Codable {
    var agents: [AgentCapability]
}

enum AgentCapabilityStore {
    private static let configFileName = "AgentCapabilities"
    private static let configFileExtension = "json"
    private static let lock = NSLock()
    private static var cachedAgents: [AgentCapability] = loadInitial()

    static var shared: [AgentCapability] {
        lock.withLock { cachedAgents }
    }

    static func agent(id: String) -> AgentCapability? {
        shared.first { $0.id == id }
    }

    /// Asynchronously refreshes the agent capability manifest from the local
    /// AdeckDaemon daemon over loopback TCP/IP without blocking the main thread.
    @discardableResult
    static func refreshFromAdeckDaemon() async -> [AgentCapability] {
        guard !hasUserOverride() else { return shared }
        guard let snapshot = try? await AdeckDaemonAgentClient.shared.fetchDesktopManifest(),
              let agents = try? decode(Data(snapshot.desktopManifestJSON.utf8)),
              !agents.isEmpty else {
            return shared
        }
        lock.withLock { cachedAgents = agents }
        syncInteractiveInputPolicies(agents)
        return agents
    }

    private static func syncInteractiveInputPolicies(_ agents: [AgentCapability]) {
        var map: [String: AgentInteractiveInputPolicy] = [:]
        for agent in agents {
            if let policy = agent.interactiveInput {
                map[agent.id] = policy
            }
        }
        if !map.isEmpty {
            AgentInteractiveInputPolicyRegistry.replaceAll(map)
        }
    }

    private static func hasUserOverride() -> Bool {
        userOverrideURLs().contains { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func loadInitial() -> [AgentCapability] {
        // 1. Honor explicit user override files if present.
        for url in userOverrideURLs() {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            do {
                let agents = try decode(Data(contentsOf: url))
                syncInteractiveInputPolicies(agents)
                return agents
            } catch {
                NSLog("Agent capability config at %@ is invalid: %@", url.path, String(describing: error))
            }
        }

        // 2. Single Source of Truth: fetch via loopback TCP/IP from AdeckDaemon
        //    (served from cached snapshot on main-thread cold start + async refresh).
        if let canonicalJSON = AdeckDaemonAgentClient.desktopManifestJSONSync() {
            do {
                let agents = try decode(Data(canonicalJSON.utf8))
                if !agents.isEmpty {
                    syncInteractiveInputPolicies(agents)
                    return agents
                }
            } catch {
                NSLog("Canonical AdeckDaemon manifest JSON is invalid: %@", String(describing: error))
            }
        }

        // 3. Fallback to bundled JSON resource during pre-daemon cold start
        //    while AdeckDaemon refreshes the live manifest asynchronously.
        AdeckDaemonManifestCache.shared.scheduleBackgroundRefresh()
        for url in fallbackBundleURLs() {
            guard FileManager.default.fileExists(atPath: url.path) else { continue }
            if let agents = try? decode(Data(contentsOf: url)), !agents.isEmpty {
                syncInteractiveInputPolicies(agents)
                return agents
            }
        }

        return []
    }

    private static func userOverrideURLs() -> [URL] {
        var urls: [URL] = []
        if let override = ProcessInfo.processInfo.environment["AGENT_TTY_AGENT_CONFIG"], !override.isEmpty {
            urls.append(expandHome(override))
        }

        urls.append(FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".agent-tty/agents.json"))

        return urls
    }

    private static func fallbackBundleURLs() -> [URL] {
        var urls: [URL] = []
        if let bundled = Bundle.main.url(forResource: configFileName, withExtension: configFileExtension) {
            urls.append(bundled)
        }
        return urls
    }

    private static func decode(_ data: Data) throws -> [AgentCapability] {
        try JSONDecoder().decode(AgentCapabilityDocument.self, from: data).agents
    }

    static func expandHome(_ path: String) -> URL {
        if path == "~" {
            return FileManager.default.homeDirectoryForCurrentUser
        }
        if path.hasPrefix("~/") {
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(String(path.dropFirst(2)))
        }
        return URL(fileURLWithPath: path)
    }

    private static let defaultConfigJSON = #"""
    {
      "agents": []
    }
    """#
}

enum AgentResumeCommand {
    /// Normalize provider/source identifiers from hooks or transcripts into
    /// canonical desktop agent IDs via AdeckDaemon's canonical manifest.
    static func canonicalAgentID(_ raw: String) -> String {
        AdeckDaemonAgentClient.canonicalDesktopIDSync(raw)
    }

    static func command(agentID: String, sessionID: String) -> String? {
        let canonical = canonicalAgentID(agentID)
        return substituted(
            template: AgentCapabilityStore.agent(id: canonical)?.detection?.resumeSessionCommand,
            sessionID: sessionID)
    }

    /// Build a shell-safe resume command preserving validated extra flags (such as
    /// permission/bypass flags and model overrides) and an optional executable name.
    static func buildCommand(
        agentID: String,
        sessionID: String,
        extraArguments: [String] = [],
        executableOverride: String? = nil
    ) -> String? {
        buildTemplatedCommand(
            agentID: agentID,
            sessionID: sessionID,
            templateProvider: { $0.detection?.resumeSessionCommand },
            extraArguments: extraArguments,
            executableOverride: executableOverride
        )
    }

    /// Build a shell-safe resume command using a persisted `AgentSessionLaunchProfile`,
    /// merging its `permissionMode` into `launchArguments` via AdeckDaemon's canonical mapper.
    static func buildCommand(
        agentID: String,
        sessionID: String,
        profile: AgentSessionLaunchProfile?
    ) -> String? {
        let canonical = canonicalAgentID(agentID)
        guard let profile, !profile.isEmpty else {
            return buildCommand(agentID: canonical, sessionID: sessionID)
        }
        let mergedExtras = AgentLaunchFlagsExtractor.mergingPermissionMode(
            profile.permissionMode,
            forAgentID: canonical,
            into: profile.launchArguments
        )
        return buildCommand(
            agentID: canonical,
            sessionID: sessionID,
            extraArguments: mergedExtras,
            executableOverride: profile.executableOverride
        )
    }

    static func forkCommand(agentID: String, sessionID: String) -> String? {
        let canonical = canonicalAgentID(agentID)
        return substituted(
            template: AgentCapabilityStore.agent(id: canonical)?.detection?.forkSessionCommand,
            sessionID: sessionID)
    }

    /// Build a shell-safe fork command preserving validated extra flags (such as
    /// permission/bypass flags and model overrides) and an optional executable name.
    static func buildForkCommand(
        agentID: String,
        sessionID: String,
        extraArguments: [String] = [],
        executableOverride: String? = nil
    ) -> String? {
        buildTemplatedCommand(
            agentID: agentID,
            sessionID: sessionID,
            templateProvider: { $0.detection?.forkSessionCommand },
            extraArguments: extraArguments,
            executableOverride: executableOverride
        )
    }

    /// Build a shell-safe fork command using a persisted `AgentSessionLaunchProfile`.
    static func buildForkCommand(
        agentID: String,
        sessionID: String,
        profile: AgentSessionLaunchProfile?
    ) -> String? {
        let canonical = canonicalAgentID(agentID)
        guard let profile, !profile.isEmpty else {
            return buildForkCommand(agentID: canonical, sessionID: sessionID)
        }
        let mergedExtras = AgentLaunchFlagsExtractor.mergingPermissionMode(
            profile.permissionMode,
            forAgentID: canonical,
            into: profile.launchArguments
        )
        return buildForkCommand(
            agentID: canonical,
            sessionID: sessionID,
            extraArguments: mergedExtras,
            executableOverride: profile.executableOverride
        )
    }

    private static func buildTemplatedCommand(
        agentID: String,
        sessionID: String,
        templateProvider: (AgentCapability) -> String?,
        extraArguments: [String],
        executableOverride: String?
    ) -> String? {
        let canonical = canonicalAgentID(agentID)
        let trimmedSession = sessionID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !SessionSnapshot.isSyntheticSessionId(trimmedSession),
              !Ghostty.Shell.containsControlCharacters(trimmedSession),
              let capability = AgentCapabilityStore.agent(id: canonical),
              let template = templateProvider(capability),
              !template.isEmpty else {
            return nil
        }

        let quotedSession: String = Ghostty.Shell.quote(trimmedSession)
        let normalizedExtras = AgentLaunchFlagsExtractor.deduplicateArguments(extraArguments)
        let safeExtras: [String] = normalizedExtras
            .filter { !$0.isEmpty && !Ghostty.Shell.containsControlCharacters($0) }
            .map { Ghostty.Shell.quote($0) }

        var parts = template.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !parts.isEmpty else { return nil }

        // Apply executable override only when it matches one of the agent's known tokens.
        if let override = executableOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
           !override.isEmpty,
           !Ghostty.Shell.containsControlCharacters(override) {
            let allowedTokens = Set((capability.detection?.tokens ?? [canonical]).map { $0.lowercased() })
            if allowedTokens.contains(override.lowercased()) {
                parts[0] = Ghostty.Shell.quote(override)
            }
        }

        let substitutedParts = parts.map { token in
            token.replacingOccurrences(of: "{{sessionId}}", with: quotedSession)
        }

        guard !safeExtras.isEmpty else {
            let cmd = substitutedParts.joined(separator: " ")
            return Ghostty.Shell.containsControlCharacters(cmd) ? nil : cmd
        }

        // Subcommand-style CLIs (`codex resume <id>`, `codex fork <id>`, `traex resume <id>`,
        // `traex fork <id>`, `kiro-cli chat --resume <id>`) expect global permission/sandbox/model
        // flags before the subcommand.
        let combined: [String]
        if let subcommandIndex = substitutedParts.firstIndex(where: {
            $0 == "resume" || $0 == "fork" || $0 == "chat"
        }), subcommandIndex > 0 {
            var rebuilt = Array(substitutedParts[..<subcommandIndex])
            rebuilt.append(contentsOf: safeExtras)
            rebuilt.append(contentsOf: substitutedParts[subcommandIndex...])
            combined = rebuilt
        } else {
            combined = substitutedParts + safeExtras
        }

        let result = combined.joined(separator: " ")
        return Ghostty.Shell.containsControlCharacters(result) ? nil : result
    }

    private static func substituted(template: String?, sessionID: String) -> String? {
        guard !SessionSnapshot.isSyntheticSessionId(sessionID), let template, !template.isEmpty else { return nil }
        return template.replacingOccurrences(of: "{{sessionId}}", with: sessionID)
    }

    static func agentID(forShellCommand command: String) -> String? {
        for executable in shellExecutables(in: command).reversed() {
            let name = (executable as NSString).lastPathComponent.lowercased()
            for capability in AgentCapabilityStore.shared {
                guard capability.detection?.resumeSessionCommand?.isEmpty == false else { continue }
                let tokens = capability.detection?.tokens ?? [capability.id]
                if tokens.contains(where: { matchesExecutable(name, token: $0.lowercased()) }) {
                    return capability.id
                }
            }
        }
        return nil
    }

    /// Whether `command` already resumes or continues a specific session, so the
    /// restore hint (which offers the *last* session) would be redundant. This
    /// is intentionally conservative: it matches explicit resume/continue
    /// subcommands and long flags plus `-r`, but not `-c` — Codex overloads
    /// `-c key=value` for config, so treating it as "continue" would wrongly
    /// suppress the hint on a fresh run.
    static func commandSpecifiesSession(_ command: String) -> Bool {
        let words = command.split(whereSeparator: \.isWhitespace).map { String($0).lowercased() }
        for word in words {
            if word == "resume" || word == "continue" || word == "fork" || word == "-r" { return true }
            if word.hasPrefix("--resume")
                || word.hasPrefix("--continue")
                || word.hasPrefix("--session")
                || word.hasPrefix("--thread")
                || word.hasPrefix("--conversation")
                || word.hasPrefix("--fork") {
                return true
            }
        }
        return false
    }

    private static func shellExecutables(in command: String) -> [String] {
        let segments = command
            .replacingOccurrences(of: "&&", with: "\n")
            .replacingOccurrences(of: "||", with: "\n")
            .replacingOccurrences(of: ";", with: "\n")
            .replacingOccurrences(of: "|", with: "\n")
            .split(separator: "\n")

        return segments.compactMap { segment in
            var words = segment.split(whereSeparator: \.isWhitespace).map(String.init)
            guard !words.isEmpty else { return nil }

            while let first = words.first, isEnvironmentAssignment(first) {
                words.removeFirst()
            }

            while let first = words.first {
                let wrapper = (first as NSString).lastPathComponent.lowercased()
                switch wrapper {
                case "command", "exec", "nohup":
                    words.removeFirst()
                case "env":
                    words.removeFirst()
                    while let option = words.first,
                          option.hasPrefix("-") || isEnvironmentAssignment(option) {
                        words.removeFirst()
                    }
                case "sudo":
                    words.removeFirst()
                    while let option = words.first, option.hasPrefix("-") {
                        let consumesValue = [
                            "-C", "-D", "-g", "-h", "-p", "-R", "-T", "-u",
                            "--chdir", "--chroot", "--close-from", "--command-timeout",
                            "--group", "--host", "--prompt", "--user",
                        ].contains(option)
                        words.removeFirst()
                        if consumesValue, !words.isEmpty {
                            words.removeFirst()
                        }
                    }
                case "npx", "pnpx", "bunx":
                    words.removeFirst()
                    while let option = words.first, option.hasPrefix("-") {
                        words.removeFirst()
                    }
                    return words.first.map(strippingShellQuotes)
                default:
                    return strippingShellQuotes(first)
                }
            }
            return nil
        }
    }

    private static func isEnvironmentAssignment(_ word: String) -> Bool {
        guard let equals = word.firstIndex(of: "="), equals != word.startIndex else { return false }
        let name = word[..<equals]
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    private static func matchesExecutable(_ executable: String, token: String) -> Bool {
        executable == token
            || executable == "\(token)-agent"
            || executable == "\(token)-code"
    }

    private static func strippingShellQuotes(_ word: String) -> String {
        word.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    }
}
