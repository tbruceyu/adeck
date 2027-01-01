import Foundation
import AdeckCore
import Yams

// MARK: - Hook Identifiers

private enum HookId {
    static let current = "adeck"
    static let opencodePluginIdentifier = "plugins/adeck.js"
    /// Match only Adeck's own bridge/hook commands so third-party hooks
    /// can coexist without Adeck overwriting or deleting them.
    static let commandMarkers = ["adeck-bridge", "adeck-hook", "adeck-remote-hook"]
    static func isOurs(_ s: String) -> Bool {
        let lower = s.lowercased()
        return commandMarkers.contains(where: lower.contains)
    }
}

// MARK: - CLI Definitions

/// Hook entry format variants
enum HookFormat {
    /// Claude Code style: [{matcher, hooks: [{type, command, timeout, async}]}]
    case claude
    /// Codex/Gemini style: [{hooks: [{type, command, timeout}]}]  (no matcher)
    case nested
    /// Cursor style: [{command: "..."}]
    case flat
    /// Trae IDE / Trae CN style:
    /// {version, hooks: {event: [{matcher, loop_limit, hooks: [{type, command, timeout}]}]}}
    case traeIDE
    /// TraeCli / traex style: Codex-compatible TOML hook tables in ~/.trae/traecli.toml
    /// (`[[hooks.SessionStart]]` …). Legacy YAML `traecli.yaml` is cleaned up on install.
    case traecli
    /// GitHub Copilot CLI style: [{type, bash, timeoutSec}] with top-level version
    case copilot
    /// Kimi Code CLI style: TOML [[hooks]] arrays in ~/.kimi/config.toml
    case kimi
    /// Kiro CLI style: per-agent JSON file at ~/.kiro/agents/<name>.json
    /// with hooks keyed by camelCase event names and `timeout_ms` (#127).
    case kiroAgent
    /// VSCode extension agents (e.g. Cline) that have no shell hook system.
    /// Detection is file-poll based; no config is written on enable.
    case none
    /// Reserved for manually configured Cline-compatible hook payloads.
    case cline
    /// Hermes (Nous Research) style: YAML managed block in ~/.hermes/config.yaml
    /// where `hooks:` is a MAP of snake_case event names -> list of
    /// {matcher?, command, timeout?}. Diverged from Claude — not a fork (#226).
    case hermes
    /// Google Antigravity (`agy` CLI / IDE) — a standalone
    /// `~/.gemini/config/hooks.json` wrapped in a named-config object:
    /// `{ "<name>": { "SessionStart": [{type, command, timeout}],
    ///                "PreInvocation": [{type, command, timeout}],
    ///                "PostInvocation": [{type, command, timeout}],
    ///                "PreToolUse": [{matcher, hooks: [{type, command, timeout}]}],
    ///                "PostToolUse": [{matcher, hooks: [{type, command, timeout}]}],
    ///                "Stop": [{type, command, timeout}] } }`.
    /// Per Antigravity's `hooks.json` contract, `PreToolUse` and `PostToolUse`
    /// use grouped `{matcher, hooks}` entries, while `SessionStart`,
    /// `PreInvocation`, `PostInvocation`, and `Stop` use flat handler arrays.
    case antigravityNamed
    /// Windsurf Cascade Hooks (`~/.codeium/windsurf/hooks.json`):
    /// `{ "hooks": { "<event>": [{ "command": "...", "show_output": false }] } }`.
    case windsurf
    /// Augment Code / Auggie CLI (`~/.augment/settings.json`):
    /// Claude-style `{matcher?, hooks: [{type, command, timeout}]}` with timeouts in ms.
    case auggie
    /// Block Goose Open Plugins (`~/.agents/plugins/adeck/hooks/hooks.json`):
    /// `{ "hooks": { "<event>": [{ "matcher"?: ".*", "hooks": [{ "type": "command", "command": "..." }] }] } }`.
    case goosePlugin
    /// Charmbracelet Crush (`~/.config/crush/crush.json`):
    /// `{ "hooks": { "<event>": [{ "name": "adeck", "command": "...", "timeout": 5, "on_error"?: "allow" }] } }`.
    case crush

    var storageValue: String {
        switch self {
        case .claude: return "claude"
        case .nested: return "nested"
        case .flat: return "flat"
        case .traeIDE: return "traeIDE"
        case .traecli: return "traecli"
        case .copilot: return "copilot"
        case .kimi: return "kimi"
        case .kiroAgent: return "kiroAgent"
        case .none: return "none"
        case .cline: return "cline"
        case .hermes: return "hermes"
        case .antigravityNamed: return "antigravityNamed"
        case .windsurf: return "windsurf"
        case .auggie: return "auggie"
        case .goosePlugin: return "goosePlugin"
        case .crush: return "crush"
        }
    }

    init?(storageValue: String) {
        switch storageValue.lowercased() {
        case "claude": self = .claude
        case "nested": self = .nested
        case "flat": self = .flat
        case "traeide": self = .traeIDE
        case "traecli": self = .traecli
        case "copilot": self = .copilot
        case "kimi": self = .kimi
        case "kiroagent": self = .kiroAgent
        case "none": self = .none
        case "cline": self = .cline
        case "hermes": self = .hermes
        case "antigravitynamed": self = .antigravityNamed
        case "windsurf": self = .windsurf
        case "auggie": self = .auggie
        case "gooseplugin": self = .goosePlugin
        case "crush": self = .crush
        default: return nil
        }
    }
}

/// A CLI tool that supports hooks
struct CLIConfig {
    let name: String           // display name
    let source: String         // --source flag value
    let configPath: String     // path to config file (relative to home, or to rootOverride if set)
    let configKey: String      // top-level JSON key containing hooks ("hooks" for most)
    let format: HookFormat
    let events: [(String, Int, Bool)]  // (eventName, timeout, async)
    /// Events that require a minimum CLI version (eventName → minVersion like "2.1.89")
    var versionedEvents: [String: String] = [:]
    /// Optional root directory override. When set, `configPath` is resolved relative to this
    /// directory instead of the user's home (used by Codex to honor $CODEX_HOME).
    var rootOverride: (@Sendable () -> String)? = nil
    /// Optional override for the user-visible config path (e.g. "$CODEX_HOME/hooks.json").
    var displayPathOverride: (@Sendable () -> String)? = nil

    var fullPath: String {
        if let override = rootOverride {
            return override() + "/" + configPath
        }
        if configPath.hasPrefix("/") { return configPath }
        if configPath.hasPrefix("~/") {
            return NSHomeDirectory() + "/" + configPath.dropFirst(2)
        }
        return NSHomeDirectory() + "/\(configPath)"
    }
    var dirPath: String { (fullPath as NSString).deletingLastPathComponent }
    var displayConfigPath: String {
        if let override = displayPathOverride { return override() }
        if configPath.hasPrefix("/") || configPath.hasPrefix("~/") { return configPath }
        return "~/\(configPath)"
    }
}

struct CustomCLIConfig: Codable, Identifiable, Equatable {
    var id: String { source }
    let name: String
    let source: String
    let configPath: String
    let format: String
    let configKey: String
}

struct ConfigInstaller {
    private static let adeckDir = NSHomeDirectory() + "/.adeck"
    private static let hookScriptPath = adeckDir + "/adeck-hook.sh"
    private static let hookCommand = "~/.adeck/adeck-hook.sh"
    private static let customCLIConfigsKey = SessionSnapshot.customCLIConfigsKey
    /// Absolute path for external CLI hooks — avoids tilde expansion issues in IDE environments
    private static let bridgeCommand = adeckDir + "/adeck-bridge"
    private static let traecliConfigPath = NSHomeDirectory() + "/.trae/traecli.toml"
    private static let traecliLegacyYamlPath = NSHomeDirectory() + "/.trae/traecli.yaml"
    private static let hermesConfigPath = NSHomeDirectory() + "/.hermes/config.yaml"
    private static let piAgentDir = NSHomeDirectory() + "/.pi/agent"
    private static let piExtensionDir = NSHomeDirectory() + "/.pi/agent/extensions"
    private static let piExtensionPath = NSHomeDirectory() + "/.pi/agent/extensions/adeck.ts"
    private static let ompAgentDir = NSHomeDirectory() + "/.omp/agent"
    private static let ompExtensionDir = NSHomeDirectory() + "/.omp/agent/extensions"
    private static let ompExtensionPath = NSHomeDirectory() + "/.omp/agent/extensions/adeck.ts"
    private static let ampConfigDir = NSHomeDirectory() + "/.config/amp"
    private static let ampPluginDir = NSHomeDirectory() + "/.config/amp/plugins"
    private static let ampPluginPath = NSHomeDirectory() + "/.config/amp/plugins/adeck.ts"

    // MARK: - Codex home resolution

    /// Resolve Codex's config directory. Honors $CODEX_HOME (with a leading `~` expanded);
    /// falls back to `~/.codex`. Whitespace-only or empty values are treated as unset.
    static func codexHome() -> String {
        let raw = (ProcessInfo.processInfo.environment["CODEX_HOME"] ?? "")
            .trimmingCharacters(in: .whitespaces)
        guard !raw.isEmpty else { return NSHomeDirectory() + "/.codex" }
        if raw == "~" { return NSHomeDirectory() }
        if raw.hasPrefix("~/") { return NSHomeDirectory() + "/" + raw.dropFirst(2) }
        return raw
    }

    /// User-visible form of a Codex config path (uses `$CODEX_HOME/...` when the env var
    /// is set, otherwise `~/.codex/...`).
    static func displayCodexPath(filename: String) -> String {
        let raw = (ProcessInfo.processInfo.environment["CODEX_HOME"] ?? "")
            .trimmingCharacters(in: .whitespaces)
        return raw.isEmpty ? "~/.codex/\(filename)" : "$CODEX_HOME/\(filename)"
    }

    // MARK: - All supported CLIs

    private static let builtInCLIs: [CLIConfig] = [
        // Claude Code — uses hook script (with bridge dispatcher + nc fallback)
        CLIConfig(
            name: "Claude Code", source: "claude",
            configPath: ".claude/settings.json", configKey: "hooks",
            format: .claude,
            events: [
                ("UserPromptSubmit", 5, true),
                ("PreToolUse", 5, false),
                ("PostToolUse", 5, true),
                ("PostToolUseFailure", 5, true),
                ("PermissionRequest", 86400, false),
                ("PermissionDenied", 5, true),
                ("Stop", 5, true),
                ("StopFailure", 5, true),
                ("SubagentStart", 5, true),
                ("SubagentStop", 5, true),
                ("SessionStart", 5, false),
                ("SessionEnd", 5, true),
                ("Notification", 86400, false),
                ("PreCompact", 5, true),
                ("PostCompact", 5, true),
                ("Elicitation", 86400, false),
                ("ElicitationResult", 5, true),
                ("TaskCompleted", 5, true),
                ("TeammateIdle", 5, true),
            ],
            versionedEvents: [
                "PostToolUseFailure": "2.1.89",
                "PermissionDenied": "2.1.89",
                "StopFailure": "2.1.78",
                "PostCompact": "2.1.76",
                "Elicitation": "2.1.76",
                "ElicitationResult": "2.1.76",
                "TaskCompleted": "2.1.76",
                "TeammateIdle": "2.1.76",
            ]
        ),
        // Codex — honors $CODEX_HOME (falls back to ~/.codex)
        CLIConfig(
            name: "Codex", source: "codex",
            configPath: "hooks.json", configKey: "hooks",
            format: .nested,
            events: [
                ("SessionStart", 5, false),
                ("SessionEnd", 5, true),
                ("UserPromptSubmit", 5, false),
                ("PreToolUse", 5, false),
                ("PostToolUse", 5, false),
                ("PostToolUseFailure", 5, true),
                // Codex fires PermissionRequest before shell escalation /
                // managed-network approvals. Without this hook the panel
                // stays in "running" and the approval sound never plays —
                // see issue #145 and developers.openai.com/codex/hooks.
                ("PermissionRequest", 86400, false),
                ("Notification", 5, false),
                ("PreCompact", 5, true),
                ("Stop", 5, false),
            ],
            rootOverride: { ConfigInstaller.codexHome() },
            displayPathOverride: { ConfigInstaller.displayCodexPath(filename: "hooks.json") }
        ),
        // Gemini CLI — timeout in milliseconds
        CLIConfig(
            name: "Gemini", source: "gemini",
            configPath: ".gemini/settings.json", configKey: "hooks",
            format: .nested,
            events: [
                ("SessionStart", 10000, false),
                ("SessionEnd", 10000, false),
                ("BeforeTool", 10000, false),
                ("AfterTool", 10000, false),
                ("BeforeAgent", 10000, false),
                ("AfterAgent", 10000, false),
                ("Notification", 10000, false),
                ("PreCompress", 10000, false),
            ]
        ),
        // Cursor
        CLIConfig(
            name: "Cursor", source: "cursor",
            configPath: ".cursor/hooks.json", configKey: "hooks",
            format: .flat,
            events: [
                ("sessionStart", 5, false),
                ("sessionEnd", 5, false),
                ("beforeSubmitPrompt", 5, false),
                ("preToolUse", 5, false),
                ("postToolUse", 5, false),
                ("postToolUseFailure", 5, false),
                ("subagentStart", 5, false),
                ("subagentStop", 5, false),
                ("preCompact", 5, false),
                ("beforeShellExecution", 5, false),
                ("afterShellExecution", 5, false),
                ("beforeReadFile", 5, false),
                ("afterFileEdit", 5, false),
                ("beforeMCPExecution", 5, false),
                ("afterMCPExecution", 5, false),
                ("afterAgentThought", 5, false),
                ("afterAgentResponse", 5, false),
                ("stop", 5, false),
            ]
        ),
        // Trae
        CLIConfig(
            name: "Trae", source: "trae",
            configPath: ".trae/hooks.json", configKey: "hooks",
            format: .traeIDE,
            events: defaultEvents(for: .traeIDE)
        ),
        // Trae CN
        CLIConfig(
            name: "Trae CN", source: "traecn",
            configPath: ".trae-cn/hooks.json", configKey: "hooks",
            format: .traeIDE,
            events: defaultEvents(for: .traeIDE)
        ),
        // TraeCli / traex — modern builds read Codex-style hooks from traecli.toml
        CLIConfig(
            name: "TraeCli", source: "traecli",
            configPath: ".trae/traecli.toml", configKey: "hooks",
            format: .traecli,
            events: defaultEvents(for: .traecli)
        ),
        // Qoder — Claude Code fork
        CLIConfig(
            name: "Qoder", source: "qoder",
            configPath: ".qoder/settings.json", configKey: "hooks",
            format: .claude,
            events: defaultEvents(for: .claude)
        ),
        // Factory — Claude Code fork (uses "droid" as source identifier)
        CLIConfig(
            name: "Factory", source: "droid",
            configPath: ".factory/settings.json", configKey: "hooks",
            format: .claude,
            events: defaultEvents(for: .claude)
        ),
        // CodeBuddy — Claude Code fork
        CLIConfig(
            name: "CodeBuddy", source: "codebuddy",
            configPath: ".codebuddy/settings.json", configKey: "hooks",
            format: .claude,
            events: defaultEvents(for: .claude)
        ),
        // CodyBuddyCN — CodeBuddy CN variant
        CLIConfig(
            name: "CodyBuddyCN", source: "codybuddycn",
            configPath: ".codybuddycn/settings.json", configKey: "hooks",
            format: .claude,
            events: defaultEvents(for: .claude)
        ),
        // StepFun — Claude Code fork
        CLIConfig(
            name: "StepFun", source: "stepfun",
            configPath: ".stepfun/settings.json", configKey: "hooks",
            format: .claude,
            events: defaultEvents(for: .claude)
        ),
        // AntiGravity — Claude Code fork
        CLIConfig(
            name: "AntiGravity", source: "antigravity",
            configPath: ".antigravity/settings.json", configKey: "hooks",
            format: .claude,
            events: defaultEvents(for: .claude)
        ),
        // Google Antigravity (Gemini-based IDE/CLI) — NOT the Claude-fork above.
        // Reads a STANDALONE ~/.gemini/config/hooks.json (NOT Gemini-CLI's
        // settings.json "hooks" key) wrapped in a named-config object keyed by
        // "adeck". Event names are Claude-style PascalCase; stdin carries no
        // hook_event_name, so each command needs --event <Event> (#215).
        CLIConfig(
            name: "Google Antigravity", source: "google-antigravity",
            configPath: ".gemini/config/hooks.json", configKey: "adeck",
            format: .antigravityNamed,
            events: defaultEvents(for: .antigravityNamed),
            rootOverride: { NSHomeDirectory() }
        ),
        // WorkBuddy — Claude Code fork
        CLIConfig(
            name: "WorkBuddy", source: "workbuddy",
            configPath: ".workbuddy/settings.json", configKey: "hooks",
            format: .claude,
            events: defaultEvents(for: .claude)
        ),
        // Hermes (Nous Research) — NOT a Claude Code fork. Reads shell hooks from
        // ~/.hermes/config.yaml under a `hooks:` map keyed by snake_case event
        // names. Writing settings.json (the old behavior) meant Hermes never even
        // parsed the file, so events never fired (#226).
        CLIConfig(
            name: "Hermes", source: "hermes",
            configPath: ".hermes/config.yaml", configKey: "hooks",
            format: .hermes,
            events: defaultEvents(for: .hermes)
        ),
        // Qwen Code — timeout in milliseconds
        CLIConfig(
            name: "Qwen Code", source: "qwen",
            configPath: ".qwen/settings.json", configKey: "hooks",
            format: .claude,
            events: [
                ("UserPromptSubmit", 5000, true),
                ("PreToolUse", 5000, false),
                ("PostToolUse", 5000, true),
                ("PostToolUseFailure", 5000, true),
                ("PermissionRequest", 86400000, false),
                ("Stop", 5000, true),
                ("SubagentStart", 5000, true),
                ("SubagentStop", 5000, true),
                ("SessionStart", 5000, false),
                ("SessionEnd", 5000, true),
                ("Notification", 86400000, false),
                ("PreCompact", 5000, true),
            ]
        ),
        // GitHub Copilot CLI
        CLIConfig(
            name: "Copilot", source: "copilot",
            configPath: ".copilot/hooks/adeck.json", configKey: "hooks",
            format: .copilot,
            events: [
                ("sessionStart", 5, false),
                ("sessionEnd", 5, true),
                ("userPromptSubmitted", 5, false),
                ("preToolUse", 5, false),
                ("postToolUse", 5, true),
                ("agentStop", 5, true),
                ("errorOccurred", 5, true),
            ]
        ),
        // Kimi Code CLI — TOML hooks in ~/.kimi/config.toml
        CLIConfig(
            name: "Kimi Code CLI", source: "kimi",
            configPath: ".kimi/config.toml", configKey: "hooks",
            format: .kimi,
            events: defaultEvents(for: .kimi)
        ),
        // Kiro CLI — agent-scoped JSON at ~/.kiro/agents/adeck.json.
        // User must launch with `kiro --agent adeck` for hooks to fire (#127).
        CLIConfig(
            name: "Kiro", source: "kiro",
            configPath: ".kiro/agents/adeck.json", configKey: "hooks",
            format: .kiroAgent,
            events: defaultEvents(for: .kiroAgent)
        ),
        // Pi — TypeScript extension auto-discovered from ~/.pi/agent/extensions.
        CLIConfig(
            name: "Pi",
            source: "pi",
            configPath: ".pi/agent/extensions/adeck.ts", configKey: "",
            format: .none,
            events: []
        ),
        // Oh My Pi / OMP — TypeScript extension loaded from ~/.omp/agent/extensions.
        CLIConfig(
            name: "Oh My Pi",
            source: "omp",
            configPath: ".omp/agent/extensions/adeck.ts",
            configKey: "",
            format: .none,
            events: []
        ),
        // Windsurf Cascade — user-level Cascade Hooks at ~/.codeium/windsurf/hooks.json.
        CLIConfig(
            name: "Windsurf",
            source: "windsurf",
            configPath: ".codeium/windsurf/hooks.json",
            configKey: "hooks",
            format: .windsurf,
            events: defaultEvents(for: .windsurf)
        ),
        // Sourcegraph Amp — TypeScript plugin auto-discovered from ~/.config/amp/plugins.
        CLIConfig(
            name: "Amp",
            source: "amp",
            configPath: ".config/amp/plugins/adeck.ts",
            configKey: "",
            format: .none,
            events: []
        ),
        // Augment Code / Auggie CLI — Claude-style hooks in ~/.augment/settings.json (timeout in ms).
        CLIConfig(
            name: "Auggie",
            source: "auggie",
            configPath: ".augment/settings.json",
            configKey: "hooks",
            format: .auggie,
            events: defaultEvents(for: .auggie)
        ),
        // Block Goose — Open Plugins hooks at ~/.agents/plugins/adeck/hooks/hooks.json.
        CLIConfig(
            name: "Goose",
            source: "goose",
            configPath: ".agents/plugins/adeck/hooks/hooks.json",
            configKey: "hooks",
            format: .goosePlugin,
            events: defaultEvents(for: .goosePlugin)
        ),
        // Charmbracelet Crush — lifecycle hooks in ~/.config/crush/crush.json.
        CLIConfig(
            name: "Crush",
            source: "crush",
            configPath: ".config/crush/crush.json",
            configKey: "hooks",
            format: .crush,
            events: defaultEvents(for: .crush)
        ),
    ]

    static var allCLIs: [CLIConfig] {
        builtInCLIs + customCLIs()
    }

    /// Non-Claude CLIs (installed via bridge binary directly)
    private static var externalCLIs: [CLIConfig] {
        allCLIs.filter { $0.source != "claude" }
    }

    static func defaultEvents(for format: HookFormat) -> [(String, Int, Bool)] {
        switch format {
        case .claude:
            return [
                ("UserPromptSubmit", 5, true),
                ("PreToolUse", 5, false),
                ("PostToolUse", 5, true),
                ("SessionStart", 5, false),
                ("SessionEnd", 5, true),
                ("Stop", 5, true),
                ("SubagentStart", 5, true),
                ("SubagentStop", 5, true),
                ("Notification", 86400, false),
                ("PreCompact", 5, true),
            ]
        case .nested:
            return [
                ("SessionStart", 5, false),
                ("SessionEnd", 5, true),
                ("UserPromptSubmit", 5, false),
                ("PreToolUse", 5, false),
                ("PostToolUse", 5, false),
                ("Stop", 5, false),
            ]
        case .flat, .traeIDE:
            return [
                ("beforeSubmitPrompt", 5, false),
                ("beforeShellExecution", 5, false),
                ("afterShellExecution", 5, false),
                ("beforeReadFile", 5, false),
                ("afterFileEdit", 5, false),
                ("beforeMCPExecution", 5, false),
                ("afterMCPExecution", 5, false),
                ("afterAgentThought", 5, false),
                ("afterAgentResponse", 5, false),
                ("stop", 5, false),
            ]
        case .traecli:
            // Modern traex/traecli reads PascalCase Codex-style events from traecli.toml
            // (see [[hooks.SessionStart]] tables). Snake_case YAML matchers are legacy.
            return [
                ("SessionStart", 5, false),
                ("SessionEnd", 5, true),
                ("UserPromptSubmit", 5, true),
                ("PreToolUse", 5, false),
                ("PostToolUse", 5, true),
                ("PostToolUseFailure", 5, true),
                ("PermissionRequest", 86400, false),
                ("Notification", 86400, false),
                ("SubagentStart", 5, true),
                ("SubagentStop", 5, true),
                ("Stop", 5, true),
                ("PreCompact", 5, true),
                ("PostCompact", 5, true),
            ]
        case .copilot:
            return [
                ("sessionStart", 5, false),
                ("sessionEnd", 5, true),
                ("userPromptSubmitted", 5, false),
                ("preToolUse", 5, false),
                ("postToolUse", 5, true),
                ("agentStop", 5, true),
                ("errorOccurred", 5, true),
            ]
        case .kimi:
            // Kimi Code CLI limits: max timeout 600, no PermissionRequest event
            return [
                ("UserPromptSubmit", 5, true),
                ("PreToolUse", 5, false),
                ("PostToolUse", 5, true),
                ("PostToolUseFailure", 5, true),
                ("Stop", 5, true),
                ("SubagentStart", 5, true),
                ("SubagentStop", 5, true),
                ("SessionStart", 5, false),
                ("SessionEnd", 5, true),
                ("Notification", 600, false),
                ("PreCompact", 5, true),
            ]
        case .kiroAgent:
            // Kiro CLI hook events (camelCase). Timeouts are stored in seconds here
            // and converted to `timeout_ms` at install time.
            return [
                ("agentSpawn", 5, false),
                ("userPromptSubmit", 5, true),
                ("preToolUse", 5, false),
                ("postToolUse", 5, true),
                ("stop", 5, true),
            ]
        case .hermes:
            // Hermes event names (snake_case). Timeouts in seconds (Hermes default
            // 60, max 300). Keep status events lightweight; do NOT register a
            // long-timeout blocking permission event — Hermes uses
            // pre_approval_request/post_approval_response, not a Claude-style
            // PermissionRequest, so permission/question handling is left out of
            // v1 (#226).
            return [
                ("pre_tool_call", 5, false),
                ("post_tool_call", 5, false),
                ("pre_llm_call", 5, false),
                ("post_llm_call", 5, false),
                ("on_session_start", 5, false),
                ("on_session_end", 5, false),
                ("subagent_stop", 5, false),
            ]
        case .cline:
            return []
        case .none:
            return []
        case .antigravityNamed:
            // Antigravity (`agy`) hooks.json uses PascalCase event names with
            // timeouts in SECONDS (docs default 30). PreToolUse/PostToolUse use grouped
            // `{matcher, hooks}` entries; SessionStart/PreInvocation/PostInvocation/Stop are flat.
            // PreToolUse keeps the 30s default because a killed hook counts as denial.
            return [
                ("SessionStart", 5, false),
                ("PreInvocation", 5, false),
                ("PostInvocation", 5, false),
                ("PreToolUse", 30, false),
                ("PostToolUse", 5, false),
                ("Stop", 5, false),
            ]
        case .windsurf:
            return [
                ("pre_user_prompt", 5, false),
                ("pre_read_code", 5, false),
                ("post_read_code", 5, true),
                ("pre_write_code", 5, false),
                ("post_write_code", 5, true),
                ("pre_run_command", 5, false),
                ("post_run_command", 5, true),
                ("pre_mcp_tool_use", 5, false),
                ("post_mcp_tool_use", 5, true),
                ("post_cascade_response", 5, true),
            ]
        case .auggie:
            // Auggie timeouts are in milliseconds.
            return [
                ("SessionStart", 5000, false),
                ("UserPromptSubmit", 5000, false),
                ("PreToolUse", 5000, false),
                ("PostToolUse", 5000, true),
                ("Stop", 5000, true),
                ("SessionEnd", 5000, true),
            ]
        case .goosePlugin:
            return [
                ("SessionStart", 5, false),
                ("PreToolUse", 5, false),
                ("PostToolUse", 5, true),
                ("Stop", 5, true),
            ]
        case .crush:
            return [
                ("PreToolUse", 5, false),
                ("PostToolUse", 5, true),
                ("Stop", 5, true),
            ]
        }
    }

    static func customCLIConfigs() -> [CustomCLIConfig] {
        guard let data = UserDefaults.standard.data(forKey: customCLIConfigsKey),
              let items = try? JSONDecoder().decode([CustomCLIConfig].self, from: data) else {
            return []
        }
        return items
    }

    private static func saveCustomCLIConfigs(_ items: [CustomCLIConfig]) {
        guard let data = try? JSONEncoder().encode(items) else { return }
        UserDefaults.standard.set(data, forKey: customCLIConfigsKey)
    }

    static func customCLIs() -> [CLIConfig] {
        customCLIConfigs().compactMap { item in
            guard let format = HookFormat(storageValue: item.format) else { return nil }
            return CLIConfig(
                name: item.name,
                source: item.source,
                configPath: item.configPath,
                configKey: item.configKey,
                format: format,
                events: defaultEvents(for: format)
            )
        }
    }

    static func addCustomCLI(
        name: String,
        source: String,
        configPath: String,
        format: HookFormat,
        configKey: String = "hooks"
    ) -> (ok: Bool, message: String) {
        let normalizedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedSource = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedConfigPath = configPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedConfigKey = configKey.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !normalizedName.isEmpty else { return (false, L10n.shared["custom_cli_name_required"]) }
        guard !normalizedSource.isEmpty else { return (false, L10n.shared["custom_cli_source_required"]) }
        guard normalizedSource.range(of: #"^[a-z0-9_-]+$"#, options: .regularExpression) != nil else {
            return (false, L10n.shared["custom_cli_source_invalid"])
        }
        guard !normalizedConfigPath.isEmpty else { return (false, L10n.shared["custom_cli_path_required"]) }
        guard !normalizedConfigKey.isEmpty else { return (false, L10n.shared["custom_cli_key_required"]) }

        let builtInSources = Set(builtInCLIs.map(\.source))
        guard !builtInSources.contains(normalizedSource) else {
            return (
                false,
                L10n.shared["custom_cli_source_builtin"]
                    .replacingOccurrences(of: "%@", with: normalizedSource)
            )
        }

        var items = customCLIConfigs()
        let entry = CustomCLIConfig(
            name: normalizedName,
            source: normalizedSource,
            configPath: normalizedConfigPath,
            format: format.storageValue,
            configKey: normalizedConfigKey
        )
        if let idx = items.firstIndex(where: { $0.source == normalizedSource }) {
            items[idx] = entry
        } else {
            items.append(entry)
        }
        saveCustomCLIConfigs(items)
        return (true, L10n.shared["custom_cli_saved"])
    }

    @discardableResult
    static func removeCustomCLI(source: String) -> Bool {
        let normalizedSource = source.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var items = customCLIConfigs()
        let originalCount = items.count
        items.removeAll { $0.source == normalizedSource }
        guard items.count != originalCount else { return false }
        saveCustomCLIConfigs(items)
        return true
    }

    /// Hook script version — bump this when the script template changes
    private static let hookScriptVersion = 8

    /// Hook script for Claude Code (dispatcher: bridge binary → nc fallback)
    private static let hookScript = """
        #!/bin/bash
        # Adeck hook v\(hookScriptVersion) — native bridge with shell fallback
        SOCK="${ADECK_HOOK_SOCKET_PATH:-/tmp/adeck-hook-$(id -u).sock}"
        BRIDGE="$HOME/.adeck/adeck-bridge"
        if [[ "$SOCK" == *-debug.sock ]] && [ -x "$HOME/.adeck/adeck-bridge-debug" ]; then
          BRIDGE="$HOME/.adeck/adeck-bridge-debug"
        fi
        if [ -x "$BRIDGE" ]; then
          exec "$BRIDGE" "$@"
        fi
        # Fallback: original shell approach (no binary installed yet)
        [ -S "$SOCK" ] || exit 0
        INPUT=$(cat)
        _ITERM_GUID="${ITERM_SESSION_ID##*:}"
        TERM_INFO="\\"_term_app\\":\\"${TERM_PROGRAM:-}\\",\\"_iterm_session\\":\\"${_ITERM_GUID:-}\\",\\"_tty\\":\\"$(tty 2>/dev/null || true)\\",\\"_ppid\\":$PPID"
        PATCHED="${INPUT%\\}},${TERM_INFO}}"
        if echo "$INPUT" | grep -q '"PermissionRequest"'; then
          echo "$PATCHED" | nc -U -w 120 "$SOCK" 2>/dev/null || true
        else
          echo "$PATCHED" | nc -U -w 2 "$SOCK" 2>/dev/null || true
        fi
        """

    // MARK: - OpenCode plugin paths

    private static let opencodePluginDir = NSHomeDirectory() + "/.config/opencode/plugins"
    private static let opencodePluginPath = NSHomeDirectory() + "/.config/opencode/plugins/adeck.js"
    private static let opencodeConfigPath = NSHomeDirectory() + "/.config/opencode/config.json"
    private static let opencodeConfigPathNew = NSHomeDirectory() + "/.config/opencode/opencode.json"
    // OpenCode recommends opencode.jsonc (with-comments). When the user already
    // has it we should merge our plugin entry there instead of resurrecting
    // opencode.json. See issue #132.
    private static let opencodeConfigPathJsonc = NSHomeDirectory() + "/.config/opencode/opencode.jsonc"

    // MARK: - Install / Uninstall

    static func install() -> Bool {
        let fm = FileManager.default

        // Ensure ~/.adeck directory
        try? fm.createDirectory(atPath: adeckDir, withIntermediateDirectories: true)

        // Install hook script + bridge binary (shared by all CLIs)
        installHookScript(fm: fm)
        installBridgeBinary(fm: fm)
        installAgentControlSkill(fm: fm)

        // Install hooks for each enabled CLI that is actually installed (or explicitly opted-in)
        var ok = true
        for cli in allCLIs {
            // The Cline VS Code extension only discovers global hooks under its
            // protected Documents folder, so
            // silently managing it at app launch triggers a Documents prompt.
            // Keep accepting manually installed Cline hook events, but never
            // read or write the protected global hook directory automatically.
            guard cli.format != .cline else { continue }
            guard shouldManageCLI(source: cli.source) else { continue }
            if cli.source == "claude" {
                if !installClaudeHooks(cli: cli, fm: fm) { ok = false }
            } else if cli.source == "traecli" {
                if !installTraecliHooks(fm: fm) { ok = false }
            } else if cli.format == .hermes {
                if !installHermesHooks(fm: fm) { ok = false }
            } else if cli.source == "pi" || cli.source == "omp" || cli.source == "amp" {
                continue
            } else {
                if !installExternalHooks(cli: cli, fm: fm) { ok = false }
            }
        }

        // Codex requires hooks = true in config.toml
        if shouldManageCLI(source: "codex"),
           fm.fileExists(atPath: codexHome()) {
            enableCodexHooksConfig(fm: fm)
        }

        // Cursor CLI requires display.showStatusIndicators = true in cli-config.json
        // to emit native terminal title execution status.
        if shouldManageCLI(source: "cursor"),
           fm.fileExists(atPath: cursorHome()) {
            enableCursorStatusIndicatorsConfig(fm: fm)
        }

        // Install OpenCode plugin
        if shouldManageCLI(source: "opencode") {
            if !installOpencodePlugin(fm: fm) { ok = false }
        }

        // Install pi extension
        if shouldManageCLI(source: "pi") {
            if !installPiExtension(fm: fm) { ok = false }
        }

        // Install Oh My Pi / OMP extension
        if shouldManageCLI(source: "omp") {
            if !installOmpExtension(fm: fm) { ok = false }
        }

        // Install Sourcegraph Amp plugin
        if shouldManageCLI(source: "amp") {
            if !installAmpPlugin(fm: fm) { ok = false }
        }

        return ok
    }

    static func uninstall() {
        let fm = FileManager.default
        let isDebug = SocketPath.isDebugBundleIdentifier(Bundle.main.bundleIdentifier)
        try? fm.removeItem(atPath: SocketPath.bridgeBinaryPath())
        if !isDebug {
            try? fm.removeItem(atPath: hookScriptPath)
        }

        for cli in allCLIs {
            if cli.source == "traecli" {
                uninstallTraecliHooks(fm: fm)
            } else if cli.format == .hermes {
                uninstallHermesHooks(fm: fm)
            } else if cli.source == "pi" {
                uninstallPiExtension(fm: fm)
            } else if cli.source == "omp" {
                uninstallOmpExtension(fm: fm)
            } else if cli.source == "amp" {
                uninstallAmpPlugin(fm: fm)
            } else {
                uninstallHooks(cli: cli, fm: fm)
            }
        }

        uninstallOpencodePlugin(fm: fm)
        uninstallAgentControlSkill(fm: fm)
    }

    /// Check if Claude Code hooks are installed
    static func isInstalled() -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: hookScriptPath) else { return false }
        return isHooksInstalled(for: allCLIs[0], fm: fm)
    }

    /// Check if a specific CLI's hooks are installed
    static func isInstalled(source: String) -> Bool {
        if source == "opencode" { return isOpencodePluginInstalled(fm: FileManager.default) }
        if source == "pi" { return isPiExtensionInstalled(fm: FileManager.default) }
        if source == "omp" { return isOmpExtensionInstalled(fm: FileManager.default) }
        if source == "amp" { return isAmpPluginInstalled(fm: FileManager.default) }
        if source == "traecli" { return isTraecliHooksInstalled(fm: FileManager.default) }
        if source == "hermes" { return isHermesHooksInstalled(fm: FileManager.default) }
        if source == "cline" || source == "aider" { return false }
        guard let cli = allCLIs.first(where: { $0.source == source }) else { return false }
        return isHooksInstalled(for: cli, fm: FileManager.default)
    }

    /// Check if CLI directory exists (tool is installed on this machine)
    /// Installation probe for a built-in Agent CLI or IDE.
    struct CLIInstallProbe: Equatable, Sendable {
        let binaries: [String]
        let appBundles: [String]
    }

    /// Canonical executable / macOS `.app` probes for every built-in CLI source.
    /// Detecting actual executables or app bundles prevents stale or skill-created
    /// dot-directories (`~/.hermes`, `~/.qwen`, `~/.copilot`, `~/.kimi`, `~/.kiro`,
    /// `~/.pi`, shared `~/.gemini` / `~/.trae`) from falsely marking uninstalled
    /// agents as installed.
    static func installProbe(for source: String) -> CLIInstallProbe? {
        switch source {
        case "claude":
            return CLIInstallProbe(binaries: ["claude"], appBundles: [])
        case "codex":
            return CLIInstallProbe(binaries: ["codex"], appBundles: [])
        case "gemini":
            return CLIInstallProbe(binaries: ["gemini"], appBundles: [])
        case "opencode":
            return CLIInstallProbe(binaries: ["opencode"], appBundles: [])
        case "cursor":
            return CLIInstallProbe(binaries: ["cursor-agent", "cursor"], appBundles: ["Cursor.app"])
        case "trae":
            return CLIInstallProbe(binaries: [], appBundles: ["Trae.app"])
        case "traecn":
            return CLIInstallProbe(binaries: [], appBundles: ["Trae CN.app"])
        case "traecli":
            return CLIInstallProbe(binaries: ["traecli", "traex"], appBundles: [])
        case "qoder":
            return CLIInstallProbe(binaries: ["qodercli", "qoder"], appBundles: ["Qoder.app"])
        case "droid":
            return CLIInstallProbe(binaries: ["droid", "factory"], appBundles: [])
        case "codebuddy":
            return CLIInstallProbe(binaries: ["codebuddy"], appBundles: ["CodeBuddy.app"])
        case "codybuddycn":
            return CLIInstallProbe(
                binaries: ["codybuddycn", "codebuddycn"],
                appBundles: ["CodeBuddy CN.app", "CodyBuddyCN.app"]
            )
        case "stepfun":
            return CLIInstallProbe(binaries: ["stepfun"], appBundles: [])
        case "antigravity":
            return CLIInstallProbe(binaries: ["antigravity"], appBundles: [])
        case "google-antigravity":
            return CLIInstallProbe(binaries: ["agy"], appBundles: ["Antigravity.app"])
        case "workbuddy":
            return CLIInstallProbe(binaries: ["workbuddy"], appBundles: ["WorkBuddy.app"])
        case "hermes":
            return CLIInstallProbe(binaries: ["hermes"], appBundles: [])
        case "qwen":
            return CLIInstallProbe(binaries: ["qwen", "qwen-code"], appBundles: [])
        case "copilot":
            return CLIInstallProbe(binaries: ["copilot", "github-copilot-cli"], appBundles: [])
        case "kimi":
            return CLIInstallProbe(binaries: ["kimi", "kimi-cli"], appBundles: [])
        case "kiro":
            return CLIInstallProbe(binaries: ["kiro", "kiro-cli"], appBundles: ["Kiro.app"])
        case "pi":
            return CLIInstallProbe(binaries: ["pi"], appBundles: [])
        case "omp":
            return CLIInstallProbe(binaries: ["omp"], appBundles: [])
        case "windsurf":
            return CLIInstallProbe(binaries: ["windsurf"], appBundles: ["Windsurf.app"])
        case "amp":
            return CLIInstallProbe(binaries: ["amp"], appBundles: [])
        case "auggie":
            return CLIInstallProbe(binaries: ["auggie"], appBundles: [])
        case "goose":
            return CLIInstallProbe(binaries: ["goose"], appBundles: ["Goose.app"])
        case "crush":
            return CLIInstallProbe(binaries: ["crush"], appBundles: [])
        case "aider":
            return CLIInstallProbe(binaries: ["aider"], appBundles: [])
        default:
            return nil
        }
    }

    /// Resolve the first executable binary path matching `source` across `searchDirectories`.
    static func detectedBinaryPath(
        for source: String,
        searchDirectories: [String]? = nil,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> String? {
        guard let probe = installProbe(for: source), !probe.binaries.isEmpty else {
            return nil
        }
        let binDirs = searchDirectories ?? defaultBinarySearchDirectories(
            homeDirectory: homeDirectory,
            fileManager: fileManager
        )
        for name in probe.binaries {
            for dir in binDirs {
                let candidate = (dir as NSString).appendingPathComponent(name)
                var isDir: ObjCBool = false
                if fileManager.fileExists(atPath: candidate, isDirectory: &isDir),
                   !isDir.boolValue,
                   fileManager.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    /// Standard binary search directories for macOS GUI apps (which inherit a minimal `PATH`).
    static func defaultBinarySearchDirectories(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> [String] {
        var seen: Set<String> = []
        var result: [String] = []

        func add(_ directory: String) {
            guard !directory.isEmpty else { return }
            let expanded = (directory as NSString).expandingTildeInPath
            guard seen.insert(expanded).inserted else { return }
            result.append(expanded)
        }

        for directory in (environment["PATH"] ?? "").split(separator: ":") {
            add(String(directory))
        }

        for directory in [
            "\(homeDirectory)/.local/bin",
            "\(homeDirectory)/bin",
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(homeDirectory)/.bun/bin",
            "\(homeDirectory)/.deno/bin",
            "\(homeDirectory)/.cargo/bin",
            "\(homeDirectory)/.volta/bin",
            "\(homeDirectory)/.npm-global/bin",
            "\(homeDirectory)/.yarn/bin",
            "\(homeDirectory)/.opencode/bin",
            "\(homeDirectory)/.hermes/bin",
            "\(homeDirectory)/.kimi/bin",
            "\(homeDirectory)/.kiro/bin",
            "\(homeDirectory)/.asdf/shims",
            "\(homeDirectory)/.mise/shims",
            "/usr/bin",
            "/bin",
        ] {
            add(directory)
        }

        let nvm = "\(homeDirectory)/.nvm/versions/node"
        if let versions = try? fileManager.contentsOfDirectory(atPath: nvm) {
            for version in versions.sorted().reversed() {
                add("\(nvm)/\(version)/bin")
            }
        }

        let fnm = "\(homeDirectory)/.fnm/node-versions"
        if let versions = try? fileManager.contentsOfDirectory(atPath: fnm) {
            for version in versions.sorted().reversed() {
                add("\(fnm)/\(version)/installation/bin")
            }
        }

        return result
    }

    static func defaultApplicationDirectories(homeDirectory: String = NSHomeDirectory()) -> [String] {
        ["/Applications", "\(homeDirectory)/Applications"]
    }

    /// Check whether a CLI or IDE agent is genuinely installed on this Mac by probing
    /// its executable binary or `.app` bundle (rather than only checking dot-directories).
    static func detectCLIInstalled(
        source: String,
        searchDirectories: [String]? = nil,
        applicationDirectories: [String]? = nil,
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default
    ) -> Bool {
        if source == "cline" {
            return fileManager.fileExists(
                atPath: homeDirectory + "/Library/Application Support/Code/User/globalStorage/saoudrizwan.claude-dev"
            )
        }
        if let probe = installProbe(for: source) {
            let binDirs = searchDirectories ?? defaultBinarySearchDirectories(
                homeDirectory: homeDirectory,
                fileManager: fileManager
            )
            for name in probe.binaries {
                for dir in binDirs {
                    let candidate = (dir as NSString).appendingPathComponent(name)
                    var isDir: ObjCBool = false
                    if fileManager.fileExists(atPath: candidate, isDirectory: &isDir),
                       !isDir.boolValue,
                       fileManager.isExecutableFile(atPath: candidate) {
                        return true
                    }
                }
            }
            let appDirs = applicationDirectories ?? defaultApplicationDirectories(homeDirectory: homeDirectory)
            for appName in probe.appBundles {
                for dir in appDirs {
                    let candidate = (dir as NSString).appendingPathComponent(appName)
                    var isDir: ObjCBool = false
                    if fileManager.fileExists(atPath: candidate, isDirectory: &isDir),
                       isDir.boolValue {
                        return true
                    }
                }
            }
            return false
        }
        // User-defined custom CLIs do not declare a binary name; fall back to config dir presence.
        guard let cli = allCLIs.first(where: { $0.source == source }) else { return false }
        return fileManager.fileExists(atPath: cli.dirPath)
    }

    static func cliExists(source: String) -> Bool {
        detectCLIInstalled(source: source)
    }

    // Keep backward compat
    static func isCodexInstalled() -> Bool { isInstalled(source: "codex") }

    /// Whether the user has explicitly saved an enable/disable toggle for `source`.
    static func hasExplicitPreference(source: String, defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: "cli_enabled_\(source)") != nil
    }

    /// Whether automatic hook installation / repair should manage `source`.
    /// Honors explicit user opt-in/opt-out preferences; otherwise requires the CLI
    /// or IDE to be genuinely installed on this machine.
    static func shouldManageCLI(
        source: String,
        defaults: UserDefaults = .standard,
        isInstalled: ((String) -> Bool)? = nil
    ) -> Bool {
        let key = "cli_enabled_\(source)"
        if defaults.object(forKey: key) != nil {
            return defaults.bool(forKey: key)
        }
        return (isInstalled ?? cliExists)(source)
    }

    /// Whether a CLI is enabled by user (UserDefaults). Default: true.
    static func isEnabled(source: String) -> Bool {
        let key = "cli_enabled_\(source)"
        if UserDefaults.standard.object(forKey: key) == nil { return true }
        return UserDefaults.standard.bool(forKey: key)
    }

    /// Persist a single CLI's enabled preference without writing hook files on disk.
    /// Used by the pre-enable onboarding checklist before Hooks are turned on globally.
    static func setPreferenceOnly(source: String, enabled: Bool) {
        guard source != "cline" else { return }
        UserDefaults.standard.set(enabled, forKey: "cli_enabled_\(source)")
    }

    /// Snapshot of a supported Agent CLI for onboarding and Settings presentation.
    struct ManagedCLIStatus: Identifiable, Equatable, Sendable {
        var id: String { source }
        let source: String
        let name: String
        let displayConfigPath: String
        let isInstalledOnMachine: Bool
        let isEnabled: Bool
        let isHookInstalled: Bool
    }

    /// Returns all Agent CLIs whose hooks/plugins Adeck can manage, sorted with
    /// locally detected CLIs first while preserving the canonical catalog order.
    static func manageableCLIs() -> [ManagedCLIStatus] {
        var entries: [(source: String, name: String, configPath: String)] = allCLIs
            .filter { $0.format != .cline }
            .map { ($0.source, $0.name, $0.displayConfigPath) }
        if !entries.contains(where: { $0.source == "opencode" }) {
            let insertIndex = min(3, entries.count)
            entries.insert(
                ("opencode", "OpenCode", "~/.config/opencode/plugins/adeck.js"),
                at: insertIndex
            )
        }
        let binDirs = defaultBinarySearchDirectories()
        let appDirs = defaultApplicationDirectories()
        let statuses = entries.map { entry in
            let installed = detectCLIInstalled(
                source: entry.source,
                searchDirectories: binDirs,
                applicationDirectories: appDirs
            )
            let enabled = shouldManageCLI(source: entry.source, isInstalled: { _ in installed })
            return ManagedCLIStatus(
                source: entry.source,
                name: entry.name,
                displayConfigPath: entry.configPath,
                isInstalledOnMachine: installed,
                isEnabled: enabled,
                isHookInstalled: isInstalled(source: entry.source)
            )
        }
        let detected = statuses.filter(\.isInstalledOnMachine)
        let undetected = statuses.filter { !$0.isInstalledOnMachine }
        return detected + undetected
    }

    /// Toggle a single CLI on/off: installs or uninstalls its hooks.
    @discardableResult
    static func setEnabled(source: String, enabled: Bool) -> Bool {
        // Cline's extension-level global hook directory is protected by TCC.
        // Adeck deliberately does not manage it; users may install hooks
        // manually using Cline's documented project/global mechanisms.
        guard source != "cline" else { return false }
        UserDefaults.standard.set(enabled, forKey: "cli_enabled_\(source)")
        let fm = FileManager.default
        if enabled {
            installHookScript(fm: fm)
            installBridgeBinary(fm: fm)
            if source == "opencode" {
                return installOpencodePlugin(fm: fm)
            }
            if source == "pi" {
                return installPiExtension(fm: fm)
            }
            if source == "omp" {
                return installOmpExtension(fm: fm)
            }
            if source == "amp" {
                return installAmpPlugin(fm: fm)
            }
            guard let cli = allCLIs.first(where: { $0.source == source }) else { return false }
            if cli.source == "claude" {
                return installClaudeHooks(cli: cli, fm: fm)
            } else if cli.source == "traecli" {
                return installTraecliHooks(fm: fm)
            } else if cli.format == .hermes {
                return installHermesHooks(fm: fm)
            } else {
                installExternalHooks(cli: cli, fm: fm)
                if cli.source == "codex" { enableCodexHooksConfig(fm: fm) }
                if cli.source == "cursor" { enableCursorStatusIndicatorsConfig(fm: fm) }
                return isHooksInstalled(for: cli, fm: fm)
            }
        } else {
            if source == "opencode" {
                uninstallOpencodePlugin(fm: fm)
            } else if source == "pi" {
                uninstallPiExtension(fm: fm)
            } else if source == "omp" {
                uninstallOmpExtension(fm: fm)
            } else if source == "amp" {
                uninstallAmpPlugin(fm: fm)
            } else if let cli = allCLIs.first(where: { $0.source == source }) {
                if cli.source == "traecli" {
                    uninstallTraecliHooks(fm: fm)
                } else if cli.format == .hermes {
                    uninstallHermesHooks(fm: fm)
                } else {
                    uninstallHooks(cli: cli, fm: fm)
                }
            }
            return true
        }
    }

    /// Check all installed CLIs and repair missing hooks. Returns names of repaired CLIs.
    static func verifyAndRepair() -> [String] {
        let fm = FileManager.default
        // Ensure bridge binary, hook script, and adeck-control skill are current
        try? fm.createDirectory(atPath: adeckDir, withIntermediateDirectories: true)
        installBridgeBinary(fm: fm)
        installHookScript(fm: fm)
        installAgentControlSkill(fm: fm)

        var repaired: [String] = []
        for cli in allCLIs {
            guard cli.format != .cline else { continue }
            guard shouldManageCLI(source: cli.source) else { continue }
            if cli.source == "traecli" {
                if isTraecliHooksInstalled(fm: fm) { continue }
                if installTraecliHooks(fm: fm) {
                    repaired.append(cli.name)
                }
                continue
            }
            if cli.format == .hermes {
                if isHermesHooksInstalled(fm: fm) { continue }
                if installHermesHooks(fm: fm) {
                    repaired.append(cli.name)
                }
                continue
            }
            if cli.source == "pi" {
                if isPiExtensionInstalled(fm: fm) { continue }
                if installPiExtension(fm: fm) {
                    repaired.append(cli.name)
                }
                continue
            }
            if cli.source == "omp" {
                if isOmpExtensionInstalled(fm: fm) { continue }
                if installOmpExtension(fm: fm) {
                    repaired.append(cli.name)
                }
                continue
            }
            if cli.source == "amp" {
                if isAmpPluginInstalled(fm: fm) { continue }
                if installAmpPlugin(fm: fm) {
                    repaired.append(cli.name)
                }
                continue
            }
            if isHooksInstalled(for: cli, fm: fm) { continue }
            // #182: respect a user who deleted some hook events by hand — don't
            // re-add them unless nothing of ours remains or a stale entry needs
            // cleanup.
            if shouldPreservePartialHooks(for: cli, fm: fm) { continue }
            if cli.source == "claude" {
                if installClaudeHooks(cli: cli, fm: fm) {
                    repaired.append(cli.name)
                }
            } else {
                installExternalHooks(cli: cli, fm: fm)
                if cli.source == "codex" { enableCodexHooksConfig(fm: fm) }
                if cli.source == "cursor" { enableCursorStatusIndicatorsConfig(fm: fm) }
                if isHooksInstalled(for: cli, fm: fm) {
                    repaired.append(cli.name)
                }
            }
        }
        // Codex config.toml: ensure hooks = true
        if shouldManageCLI(source: "codex"),
           fm.fileExists(atPath: codexHome()) {
            enableCodexHooksConfig(fm: fm)
        }
        // Cursor cli-config.json: ensure display.showStatusIndicators = true
        if shouldManageCLI(source: "cursor"),
           fm.fileExists(atPath: cursorHome()) {
            enableCursorStatusIndicatorsConfig(fm: fm)
        }
        // OpenCode plugin
        if shouldManageCLI(source: "opencode"),
           !isOpencodePluginInstalled(fm: fm) {
            if installOpencodePlugin(fm: fm) { repaired.append("OpenCode") }
        }
        // pi extension
        if shouldManageCLI(source: "pi"),
           !isPiExtensionInstalled(fm: fm) {
            if installPiExtension(fm: fm) { repaired.append("pi") }
        }
        // Oh My Pi / OMP extension
        if shouldManageCLI(source: "omp"),
           !isOmpExtensionInstalled(fm: fm) {
            if installOmpExtension(fm: fm) { repaired.append("Oh My Pi") }
        }
        // Sourcegraph Amp plugin
        if shouldManageCLI(source: "amp"),
           !isAmpPluginInstalled(fm: fm) {
            if installAmpPlugin(fm: fm) { repaired.append("Amp") }
        }
        return repaired
    }

    // MARK: - JSONC Support

    /// Strip // and /* */ comments from JSONC, preserving strings
    static func stripJSONComments(_ input: String) -> String {
        var result = ""
        result.reserveCapacity(input.count)
        var i = input.startIndex
        let end = input.endIndex

        while i < end {
            let c = input[i]
            if c == "\"" {
                result.append(c)
                i = input.index(after: i)
                while i < end {
                    let sc = input[i]
                    result.append(sc)
                    if sc == "\\" {
                        i = input.index(after: i)
                        if i < end { result.append(input[i]) }
                    } else if sc == "\"" {
                        break
                    }
                    i = input.index(after: i)
                }
                if i < end { i = input.index(after: i) }
                continue
            }
            let next = input.index(after: i)
            if c == "/" && next < end {
                let nc = input[next]
                if nc == "/" {
                    i = input.index(after: next)
                    while i < end && input[i] != "\n" { i = input.index(after: i) }
                    continue
                } else if nc == "*" {
                    i = input.index(after: next)
                    while i < end {
                        let bi = input.index(after: i)
                        if input[i] == "*" && bi < end && input[bi] == "/" {
                            i = input.index(after: bi)
                            break
                        }
                        i = input.index(after: i)
                    }
                    continue
                }
            }
            result.append(c)
            i = input.index(after: i)
        }
        return result
    }

    /// Parse a JSON file, stripping JSONC comments first
    private static func parseJSONFile(at path: String, fm: FileManager) -> [String: Any]? {
        guard fm.fileExists(atPath: path),
              let data = fm.contents(atPath: path),
              let str = String(data: data, encoding: .utf8) else { return nil }
        let stripped = stripJSONComments(str)
        guard let strippedData = stripped.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: strippedData) as? [String: Any] else { return nil }
        return json
    }

    // MARK: - CLI Version Detection

    /// Detect installed Claude Code version by running `claude --version`.
    /// Uses `defaultBinarySearchDirectories()` so Homebrew (`/opt/homebrew/bin`),
    /// `~/.local/bin`, `~/.npm-global/bin`, `~/.bun/bin`, nvm, fnm, mise, and asdf
    /// installations are all discovered reliably in GUI app launches.
    /// Cache is guarded by a lock because `install()` and `verifyAndRepair()`
    /// can both call this from `Task.detached` since #139 (#103 review).
    private static var cachedClaudeVersion: String?
    private static let cachedClaudeVersionLock = NSLock()
    static func detectClaudeVersion(
        searchDirectories: [String]? = nil,
        fileManager: FileManager = .default
    ) -> String? {
        if searchDirectories == nil {
            cachedClaudeVersionLock.lock()
            if let cached = cachedClaudeVersion {
                cachedClaudeVersionLock.unlock()
                return cached
            }
            cachedClaudeVersionLock.unlock()
        }

        guard let claudePath = detectedBinaryPath(
            for: "claude",
            searchDirectories: searchDirectories,
            fileManager: fileManager
        ) else {
            return nil
        }
        // 5s timeout: a stuck `claude --version` used to freeze app launch (#139).
        guard let data = ProcessRunner.run(path: claudePath, args: ["--version"], timeout: 5),
              let output = String(data: data, encoding: .utf8) else {
            return nil
        }
        // Parse "2.1.92 (Claude Code)" → "2.1.92"
        let version = output.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: " ").first ?? ""
        guard !version.isEmpty else { return nil }
        if searchDirectories == nil {
            cachedClaudeVersionLock.lock()
            cachedClaudeVersion = version
            cachedClaudeVersionLock.unlock()
        }
        return version
    }

    /// Compare semver strings: returns true if `installed` >= `required`
    static func versionAtLeast(_ installed: String, _ required: String) -> Bool {
        let i = installed.split(separator: ".").compactMap { Int($0) }
        let r = required.split(separator: ".").compactMap { Int($0) }
        for idx in 0..<max(i.count, r.count) {
            let iv = idx < i.count ? i[idx] : 0
            let rv = idx < r.count ? r[idx] : 0
            if iv > rv { return true }
            if iv < rv { return false }
        }
        return true // equal
    }

    /// Filter events based on installed CLI version
    private static func compatibleEvents(for cli: CLIConfig) -> [(String, Int, Bool)] {
        guard !cli.versionedEvents.isEmpty else { return cli.events }

        // Only Claude Code needs version checking for now
        guard cli.source == "claude" else { return cli.events }
        let version = detectClaudeVersion()

        return cli.events.filter { (event, _, _) in
            guard let minVer = cli.versionedEvents[event] else { return true }
            guard let version else { return false } // can't detect version → skip risky events
            return versionAtLeast(version, minVer)
        }
    }

    // MARK: - Claude Code (special: uses hook script)

    private static func installClaudeHooks(cli: CLIConfig, fm: FileManager) -> Bool {
        let dir = cli.dirPath
        if !fm.fileExists(atPath: dir) {
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }

        // Read raw text (preserved verbatim for minimal-diff write-back).
        let originalText: String? = fm.contents(atPath: cli.fullPath).flatMap { String(data: $0, encoding: .utf8) }
        // Refuse to touch unparseable files (#89 — protect user data).
        if let text = originalText, !text.isEmpty, parseJSONFile(at: cli.fullPath, fm: fm) == nil {
            return false
        }

        let settings = parseJSONFile(at: cli.fullPath, fm: fm) ?? [:]
        var hooks = settings[cli.configKey] as? [String: Any] ?? [:]
        let events = compatibleEvents(for: cli)

        let alreadyInstalled = events.allSatisfy { (event, _, _) in
            guard let entries = hooks[event] as? [[String: Any]] else { return false }
            return entries.contains { entry in
                guard let hookList = entry["hooks"] as? [[String: Any]] else { return false }
                return hookList.contains { ($0["command"] as? String) == hookCommand }
            }
        }
        if alreadyInstalled && !hasStaleAsyncKey(hooks) { return true }

        // Remove all managed hooks first, including legacy Vibe Island entries.
        hooks = removeManagedHookEntries(from: hooks)

        // Re-install only compatible events
        for (event, timeout, _) in events {
            var eventHooks = hooks[event] as? [[String: Any]] ?? []
            let hookEntry: [String: Any] = [
                "type": "command", "command": hookCommand, "timeout": timeout,
            ]
            eventHooks.append(["matcher": "", "hooks": [hookEntry]])
            hooks[event] = eventHooks
        }

        return writeJSONWithKey(
            cli: cli,
            originalText: originalText,
            key: cli.configKey,
            value: hooks,
            fm: fm
        )
    }

    /// Minimal-diff write of a single top-level key, preserving user comments / key order / escaping.
    /// Creates the file fresh if `originalText` is nil. Returns false on any failure (caller-side #89 guard).
    private static func writeJSONWithKey(
        cli: CLIConfig,
        originalText: String?,
        key: String,
        value: Any,
        fm: FileManager
    ) -> Bool {
        let source: String = {
            if let t = originalText, !t.isEmpty { return t }
            return "{}\n"
        }()
        guard let merged = JSONMinimalEditor.setTopLevelValue(
            in: source,
            key: key,
            value: value,
            escapeCommentSequencesInStrings: cli.source == "cursor"
        ) else {
            return false
        }
        return fm.createFile(atPath: cli.fullPath, contents: Data(merged.utf8))
    }

    // MARK: - External CLIs (use bridge binary directly)

    @discardableResult
    static func installExternalHooks(cli: CLIConfig, fm: FileManager) -> Bool {
        // Cline's extension-level global hooks live under ~/Documents, a
        // macOS-protected directory. Adeck never manages that location.
        if cli.format == .cline { return false }
        if cli.format == .kimi {
            // Kimi: do not create ~/.kimi or config files unless there is already
            // evidence of an existing Kimi installation/configuration.
            let rootDir = NSHomeDirectory() + "/.kimi"
            let sessionsDir = rootDir + "/sessions"
            let hasKimiPresence =
                fm.fileExists(atPath: cli.dirPath) ||
                fm.fileExists(atPath: rootDir) ||
                fm.fileExists(atPath: sessionsDir)
            guard hasKimiPresence else { return true }
            if !fm.fileExists(atPath: cli.dirPath) {
                try? fm.createDirectory(atPath: cli.dirPath, withIntermediateDirectories: true)
            }
            return installKimiHooks(cli: cli, fm: fm)
        }

        if cli.format == .copilot {
            // Copilot: check root ~/.copilot exists, create hooks subdir if needed
            let rootDir = NSHomeDirectory() + "/.copilot"
            guard fm.fileExists(atPath: rootDir) else { return true }
            if !fm.fileExists(atPath: cli.dirPath) {
                try? fm.createDirectory(atPath: cli.dirPath, withIntermediateDirectories: true)
            }
        } else if cli.format == .kiroAgent {
            // Kiro: check ~/.kiro exists; create agents/ subdir if needed.
            let kiroRoot = NSHomeDirectory() + "/.kiro"
            guard fm.fileExists(atPath: kiroRoot) else { return true }
            if !fm.fileExists(atPath: cli.dirPath) {
                try? fm.createDirectory(atPath: cli.dirPath, withIntermediateDirectories: true)
            }
        } else if cli.format == .antigravityNamed {
            // Google Antigravity shares the ~/.gemini root with the plain Gemini
            // CLI, so we must NOT install just because ~/.gemini exists — that
            // would write a stray hooks.json into a Gemini-only user's home.
            // Gate on an Antigravity-specific marker: the shared ~/.gemini/config
            // dir (where agy-cli writes per CHANGELOG v1.0.8) or the legacy
            // ~/.gemini/antigravity-cli dir.
            let geminiRoot = NSHomeDirectory() + "/.gemini"
            let configDir = cli.dirPath                       // ~/.gemini/config
            let antigravityDir = geminiRoot + "/antigravity-cli"
            let hasAntigravityPresence =
                fm.fileExists(atPath: configDir) || fm.fileExists(atPath: antigravityDir)
            guard hasAntigravityPresence else { return true }
            if !fm.fileExists(atPath: configDir) {
                try? fm.createDirectory(atPath: configDir, withIntermediateDirectories: true)
            }
        } else if cli.format == .windsurf {
            // Windsurf Cascade Hooks: gate on ~/.codeium/windsurf or Windsurf installation.
            let windsurfDir = cli.dirPath
            let hasWindsurfPresence = fm.fileExists(atPath: windsurfDir)
                || fm.fileExists(atPath: NSHomeDirectory() + "/.codeium")
                || detectCLIInstalled(source: "windsurf", fileManager: fm)
            guard hasWindsurfPresence else { return true }
            if !fm.fileExists(atPath: windsurfDir) {
                try? fm.createDirectory(atPath: windsurfDir, withIntermediateDirectories: true)
            }
        } else if cli.format == .goosePlugin {
            // Block Goose Open Plugins live at ~/.agents/plugins/adeck/hooks/hooks.json.
            // Gate on ~/.config/goose or an installed goose binary so we never create
            // stray plugin directories for non-Goose users.
            let hasGoosePresence = fm.fileExists(atPath: NSHomeDirectory() + "/.config/goose")
                || fm.fileExists(atPath: cli.dirPath)
                || detectCLIInstalled(source: "goose", fileManager: fm)
            guard hasGoosePresence else { return true }
            if !fm.fileExists(atPath: cli.dirPath) {
                try? fm.createDirectory(atPath: cli.dirPath, withIntermediateDirectories: true)
            }
        } else if cli.format == .auggie || cli.format == .crush {
            let hasPresence = fm.fileExists(atPath: cli.dirPath)
                || detectCLIInstalled(source: cli.source, fileManager: fm)
            guard hasPresence else { return true }
            if !fm.fileExists(atPath: cli.dirPath) {
                try? fm.createDirectory(atPath: cli.dirPath, withIntermediateDirectories: true)
            }
        } else {
            guard fm.fileExists(atPath: cli.dirPath) else { return true } // CLI not installed, skip OK
        }

        // Read raw text for minimal-diff write-back.
        let originalText: String? = fm.contents(atPath: cli.fullPath).flatMap { String(data: $0, encoding: .utf8) }
        // Refuse to touch unparseable files (#89 safety guard).
        if let text = originalText, !text.isEmpty, parseJSONFile(at: cli.fullPath, fm: fm) == nil {
            return false
        }

        let root = parseJSONFile(at: cli.fullPath, fm: fm) ?? [:]
        var hooks = root[cli.configKey] as? [String: Any] ?? [:]
        if cli.source == "cursor" {
            hooks = sanitizeCursorHooks(hooks)
        }
        // Quote the path in case home directory contains spaces or special characters
        let quotedBridge = bridgeCommand.contains(" ") ? "\"\(bridgeCommand)\"" : bridgeCommand
        let baseCommand = "\(quotedBridge) --source \(cli.source)"

        for (event, timeout, _) in cli.events {
            var eventEntries = hooks[event] as? [[String: Any]] ?? []
            // Remove old hooks before adding fresh ones (ensures reinstall works)
            eventEntries.removeAll { containsOurHook($0) }

            let entry: [String: Any]
            switch cli.format {
            case .claude:
                // Qwen Code (a Claude fork) reuses this format and NEEDS timeout per entry
                // — otherwise long-running PermissionRequest hooks hang the agent (#103).
                entry = ["matcher": "*", "hooks": [["type": "command", "command": baseCommand, "timeout": timeout] as [String: Any]]]
            case .nested:
                let cmd = cli.source == "gemini" ? "\(baseCommand) --event \(event)" : baseCommand
                let hookObj: [String: Any] = ["type": "command", "command": cmd, "timeout": timeout]
                if cli.source == "gemini",
                   ["BeforeTool", "AfterTool", "Notification", "PreCompress"].contains(event) {
                    entry = ["matcher": ".*", "hooks": [hookObj]]
                } else {
                    entry = ["hooks": [hookObj]]
                }
            case .flat:
                entry = ["command": "\(baseCommand) --event \(event)"]
            case .windsurf:
                entry = [
                    "command": "\(baseCommand) --event \(event)",
                    "show_output": false,
                ]
            case .auggie:
                let auggieCmd = "\(baseCommand) --event \(event)"
                let hookObj: [String: Any] = ["type": "command", "command": auggieCmd, "timeout": timeout]
                if event == "PreToolUse" || event == "PostToolUse" {
                    entry = ["matcher": ".*", "hooks": [hookObj]]
                } else {
                    entry = ["hooks": [hookObj]]
                }
            case .goosePlugin:
                let gooseCmd = "\(baseCommand) --event \(event)"
                let hookObj: [String: Any] = ["type": "command", "command": gooseCmd]
                if event == "PreToolUse" || event == "PostToolUse" {
                    entry = ["matcher": ".*", "hooks": [hookObj]]
                } else {
                    entry = ["hooks": [hookObj]]
                }
            case .crush:
                let crushCmd = "\(baseCommand) --event \(event)"
                if event == "PreToolUse" {
                    entry = [
                        "name": HookId.current,
                        "command": crushCmd,
                        "timeout": timeout,
                        "on_error": "allow",
                    ]
                } else {
                    entry = [
                        "name": HookId.current,
                        "command": crushCmd,
                        "timeout": timeout,
                    ]
                }
            case .traeIDE:
                let traeCommand = "\(baseCommand) --event \(event)"
                entry = [
                    "matcher": "*",
                    "loop_limit": 5,
                    "hooks": [["type": "command", "command": traeCommand, "timeout": timeout] as [String: Any]],
                ]
            case .traecli:
                // Custom CLI configs that declare traecli format still use JSON-ish
                // entries; the built-in TraeCli path writes traecli.toml instead.
                entry = ["command": "\(baseCommand) --event \(event)"]
            case .copilot:
                // Copilot CLI stdin lacks session_id/hook_event_name — pass event name via flag
                let copilotCommand = "\(baseCommand) --event \(event)"
                entry = ["type": "command", "bash": copilotCommand, "timeoutSec": timeout]
            case .kimi:
                // Handled earlier in the function; should never reach here
                return false
            case .hermes:
                // Hermes uses a dedicated YAML installer (installHermesHooks);
                // never reaches the JSON external-hook path.
                return false
            case .kiroAgent:
                // Kiro entries: { command, matcher: "*", timeout_ms }. Caller declares
                // timeout in seconds for consistency with other CLIs; convert to ms here.
                entry = ["command": baseCommand, "matcher": "*", "timeout_ms": timeout * 1000]
            case .antigravityNamed:
                // Antigravity named-config entry. The outer wrapper name is the
                // configKey ("adeck"). Per Antigravity's hooks.json schema,
                // PreToolUse/PostToolUse use grouped `{matcher, hooks}` entries,
                // while SessionStart/PreInvocation/PostInvocation/Stop are flat
                // handler objects directly in the event array.
                let agyCommand = "\(baseCommand) --event \(event)"
                let handler: [String: Any] = ["type": "command", "command": agyCommand, "timeout": timeout]
                if event == "PreToolUse" || event == "PostToolUse" {
                    entry = ["matcher": "*", "hooks": [handler]]
                } else {
                    entry = handler
                }
            case .cline, .none:
                // Handled at the top of installExternalHooks; never reaches here
                return false
            }
            eventEntries.append(entry)
            hooks[event] = eventEntries
        }

        // Seed file if missing — ensure Copilot/Trae/Cursor's required "version" key lands first
        // so schema validation succeeds and key-order stays stable across installs.
        var seeded = originalText
        let needsVersion = cli.format == .copilot || cli.format == .traeIDE || cli.source == "cursor"
        if needsVersion, (originalText == nil || originalText?.isEmpty == true) {
            seeded = "{\n  \"version\": 1\n}\n"
        } else if needsVersion, root["version"] == nil {
            // Only insert `version` when the user hasn't set one themselves — don't clobber a
            // user-bumped schema version in case Copilot/Trae/Cursor ships v2+ in the future.
            if let t = originalText, let withVer = JSONMinimalEditor.setTopLevelValue(in: t, key: "version", value: 1) {
                seeded = withVer
            }
        } else if cli.format == .kiroAgent, (originalText == nil || originalText?.isEmpty == true) {
            // Kiro agent JSON requires at minimum a "name" field. Seed a minimal agent
            // skeleton so the file is a valid Kiro agent the user can launch with
            // `kiro --agent adeck`.
            seeded = """
            {
              "name": "adeck",
              "description": "Auto-generated by Adeck — relays Kiro hook events to Adeck. Launch with `kiro --agent adeck`."
            }
            """
        }

        return writeJSONWithKey(
            cli: cli,
            originalText: seeded,
            key: cli.configKey,
            value: hooks,
            fm: fm
        )
    }

    private static func asStringKeyedDict(_ any: Any) -> [String: Any]? {
        if let d = any as? [String: Any] { return d }
        if let d = any as? [AnyHashable: Any] {
            var out: [String: Any] = [:]
            out.reserveCapacity(d.count)
            for (k, v) in d {
                guard let ks = k as? String else { continue }
                out[ks] = v
            }
            return out
        }
        return nil
    }

    /// Best-effort repair for invalid YAML produced by mixed indentation under `hooks:`.
    ///
    /// This is only used as a recovery step when YAML parsing fails, to make the file
    /// parseable so it can be re-serialized via Yams.
    private static func normalizeTraecliHooksListIndentation(_ contents: String) -> String {
        let normalized = contents.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        guard let hooksIndex = lines.firstIndex(where: { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard line == trimmed else { return false } // top-level only
            return trimmed.hasPrefix("hooks:")
        }) else {
            return normalized
        }

        // Determine the intended indentation for *hook items* under hooks:
        // Only consider "- type:" / "- command:" so we don't confuse nested matcher lists.
        var hookIndent: Int?
        var i = hooksIndex + 1
        var indents: [Int] = []
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty || trimmed.hasPrefix("#") {
                i += 1
                continue
            }
            // Stop if we hit another top-level key.
            if line == trimmed, trimmed.contains(":"), !trimmed.hasPrefix("hooks:") {
                break
            }
            if trimmed.hasPrefix("- type:") || trimmed.hasPrefix("- command:") {
                indents.append(line.prefix { $0 == " " }.count)
            }
            i += 1
        }
        hookIndent = indents.min()
        guard let baseIndent = hookIndent else { return normalized }

        var out = lines
        i = hooksIndex + 1
        while i < out.count {
            let line = out[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                i += 1
                continue
            }
            // Stop when leaving hooks section (top-level key).
            if line == trimmed, trimmed.contains(":"), !trimmed.hasPrefix("hooks:") {
                break
            }

            if (trimmed.hasPrefix("- type:") || trimmed.hasPrefix("- command:")) {
                let indent = line.prefix { $0 == " " }.count
                if indent > baseIndent {
                    let delta = indent - baseIndent
                    // Shift the whole list item block left by delta spaces.
                    var j = i
                    while j < out.count {
                        let next = out[j]
                        let nextTrimmed = next.trimmingCharacters(in: .whitespaces)
                        let nextIndent = next.prefix { $0 == " " }.count

                        if j != i {
                            // Next item in the same list at the original indent ends the block.
                            if nextIndent == indent && nextTrimmed.hasPrefix("- ") {
                                break
                            }
                            // Leaving this list item (less indent + non-empty) ends the block.
                            if nextIndent < indent && !nextTrimmed.isEmpty {
                                break
                            }
                        }

                        if next.hasPrefix(String(repeating: " ", count: delta)) {
                            out[j] = String(next.dropFirst(delta))
                        }
                        j += 1
                    }
                    i = j
                    continue
                }
            }
            i += 1
        }

        return out.joined(separator: "\n")
    }

    private static func isTraecliCommandListItemStart(_ trimmed: String) -> Bool {
        // Accept exact "- type: command" and variants with trailing whitespace/comments.
        let prefix = "- type: command"
        guard trimmed.hasPrefix(prefix) else { return false }
        let rest = trimmed.dropFirst(prefix.count)
        if rest.isEmpty { return true }
        guard let c = rest.first else { return true }
        return c == " " || c == "\t" || c == "#"
    }

    private static func parseYAMLScalar(_ raw: String) -> String {
        // Handles simple single-line YAML scalars used by TraeCli config.
        let s = raw.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("'") && s.hasSuffix("'") && s.count >= 2 {
            let inner = String(s.dropFirst().dropLast())
            return inner.replacingOccurrences(of: "''", with: "'")
        }
        if s.hasPrefix("\"") && s.hasSuffix("\"") && s.count >= 2 {
            let inner = String(s.dropFirst().dropLast())
            // Minimal escape handling
            return inner
                .replacingOccurrences(of: "\\\\", with: "\\")
                .replacingOccurrences(of: "\\\"", with: "\"")
        }
        return s
    }

    private static func extractTraecliCommand(from blockLines: ArraySlice<String>) -> String? {
        for line in blockLines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("command:") else { continue }
            let raw = trimmed.dropFirst("command:".count)
            return parseYAMLScalar(String(raw))
        }
        return nil
    }

    private static func normalizeTraecliCommandForCompare(_ command: String) -> String {
        var s = command.trimmingCharacters(in: .whitespacesAndNewlines)
        // Collapse whitespace
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        guard !s.isEmpty else { return s }

        // Parse first token, allowing quoted path with spaces.
        var first = ""
        var rest = ""
        if s.hasPrefix("\"") {
            let afterQuote = s.index(after: s.startIndex)
            if let endQuote = s[afterQuote...].firstIndex(of: "\"") {
                first = String(s[afterQuote..<endQuote])
                rest = String(s[s.index(after: endQuote)...])
            } else {
                first = s
                rest = ""
            }
        } else {
            if let space = s.firstIndex(of: " ") {
                first = String(s[..<space])
                rest = String(s[space...])
            } else {
                first = s
                rest = ""
            }
        }

        first = first.trimmingCharacters(in: .whitespaces)
        rest = rest.trimmingCharacters(in: .whitespaces)
        if first.hasPrefix("~/") {
            first = NSHomeDirectory() + "/" + first.dropFirst(2)
        }
        // Normalize home prefix
        let home = NSHomeDirectory()
        if first.hasPrefix(home + "/") {
            // Keep absolute; just ensure no double slashes
            first = first.replacingOccurrences(of: "//", with: "/")
        }
        if !rest.isEmpty {
            rest = rest.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            return "\(first) \(rest)"
        }
        return first
    }

    private static func expectedTraecliCommandCandidates(source: String) -> [String] {
        let base = bridgeCommand.contains(" ") ? "\"\(bridgeCommand)\"" : bridgeCommand
        let abs = "\(bridgeCommand) --source \(source)"
        let absQuoted = "\"\(bridgeCommand)\" --source \(source)"
        let tilde = "~/.adeck/adeck-bridge --source \(source)"
        let tildeQuoted = "\"~/.adeck/adeck-bridge\" --source \(source)"
        let actualRendered = "\(base) --source \(source)"
        return [actualRendered, abs, absQuoted, tilde, tildeQuoted]
    }

    private static func isOurTraecliInjectedCommand(_ command: String, source: String) -> Bool {
        let normalized = normalizeTraecliCommandForCompare(command)
        for candidate in expectedTraecliCommandCandidates(source: source) {
            if normalized == normalizeTraecliCommandForCompare(candidate) {
                return true
            }
        }
        return false
    }

    private static func removeManagedTraecliHooksLegacy(from contents: String, source: String = "traecli") -> String {
        let normalized = contents.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var result: [String] = []
        result.reserveCapacity(lines.count)

        // Legacy compatibility: previous versions could leave extra comment lines around our hook.
        // We do NOT key off any marker token. Instead, when removing a hook by command match,
        // we also remove contiguous same-indent comment lines adjacent to that hook.

        var i = 0
        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Detect a YAML list item start like "  - type: command" (indent may vary).
            if isTraecliCommandListItemStart(trimmed) {
                let indent = line.prefix { $0 == " " }.count

                var j = i + 1
                while j < lines.count {
                    let next = lines[j]
                    let nextTrimmed = next.trimmingCharacters(in: .whitespaces)
                    let nextIndent = next.prefix { $0 == " " }.count

                    // Next item in the same list (same indent + "- ") => current block ends.
                    if nextIndent == indent && nextTrimmed.hasPrefix("- ") {
                        break
                    }
                    // Leaving the list block (less indent + non-empty) => current block ends.
                    if nextIndent < indent && !nextTrimmed.isEmpty {
                        break
                    }
                    j += 1
                }

                // Remove only if the command matches what we inject.
                if let cmd = extractTraecliCommand(from: lines[i..<j]), isOurTraecliInjectedCommand(cmd, source: source) {
                    // Expand deletion to include adjacent same-indent comment lines.
                    var start = i
                    while start > 0 {
                        let prev = lines[start - 1]
                        let prevTrimmed = prev.trimmingCharacters(in: .whitespaces)
                        let prevIndent = prev.prefix { $0 == " " }.count
                        if prevIndent == indent && prevTrimmed.hasPrefix("#") {
                            start -= 1
                            continue
                        }
                        break
                    }

                    var end = j
                    while end < lines.count {
                        let next = lines[end]
                        let nextTrimmed = next.trimmingCharacters(in: .whitespaces)
                        let nextIndent = next.prefix { $0 == " " }.count
                        if nextIndent == indent && nextTrimmed.hasPrefix("#") {
                            end += 1
                            continue
                        }
                        break
                    }

                    // Remove the already-appended leading comment lines (if any).
                    let removeCount = i - start
                    if removeCount > 0, result.count >= removeCount {
                        result.removeLast(removeCount)
                    }
                    i = end
                    continue
                }
                result.append(contentsOf: lines[i..<j])
                i = j
                continue
            }

            result.append(line)
            i += 1
        }

        while result.count >= 2 && result.suffix(2).allSatisfy({ $0.isEmpty }) {
            result.removeLast()
        }
        return result.joined(separator: "\n")
    }

    /// Remove Adeck-managed `[[hooks.Event]]` groups from traecli.toml.
    /// A group starts at `[[hooks.EventName]]` (not `…hooks]]`) and runs until
    /// the next top-level hook group / non-hooks table / EOF.
    static func removeManagedTraecliHooks(from contents: String, source: String = "traecli") -> String {
        if contents.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return contents
        }

        let normalized = contents.replacingOccurrences(of: "\r\n", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var result: [String] = []
        var i = 0

        while i < lines.count {
            let trimmed = lines[i].trimmingCharacters(in: .whitespaces)
            if isTraecliTomlHookGroupHeader(trimmed) {
                var block = [lines[i]]
                var j = i + 1
                while j < lines.count {
                    let next = lines[j].trimmingCharacters(in: .whitespaces)
                    if isTraecliTomlHookGroupHeader(next) || isTraecliTomlNonHookTableHeader(next) {
                        break
                    }
                    block.append(lines[j])
                    j += 1
                }
                let blockText = block.joined(separator: "\n")
                if blockText.contains("adeck-bridge") && blockText.contains("--source \(source)") {
                    i = j
                    continue
                }
                result.append(contentsOf: block)
                i = j
                continue
            }
            result.append(lines[i])
            i += 1
        }

        while result.count >= 2 && result.suffix(2).allSatisfy({ $0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            result.removeLast()
        }
        var out = result.joined(separator: "\n")
        if !out.isEmpty && !out.hasSuffix("\n") { out.append("\n") }
        return out
    }

    /// Merge AdeckHUD hooks into traecli.toml using Codex-style tables:
    /// `[[hooks.SessionStart]]` / `[[hooks.SessionStart.hooks]]`.
    static func mergeTraecliHooks(into contents: String, source: String = "traecli") -> String {
        var cleaned = removeManagedTraecliHooks(from: contents, source: source)
        cleaned = ensureTraecliTomlHooksFeatureEnabled(cleaned)

        let quotedBridge = bridgeCommand.contains(" ") ? "\"\(bridgeCommand)\"" : bridgeCommand
        let command = "\(quotedBridge) --source \(source)"
        var blocks: [String] = []
        for (event, timeout, _) in defaultEvents(for: .traecli) {
            var block = "[[hooks.\(event)]]\n[[hooks.\(event).hooks]]\ntype = \"command\"\ncommand = \"\(command)\""
            if timeout >= 86400 {
                block += "\ntimeout = \(timeout)"
            }
            blocks.append(block)
        }

        while cleaned.hasSuffix("\n\n") {
            cleaned.removeLast()
        }
        if !cleaned.isEmpty && !cleaned.hasSuffix("\n") {
            cleaned.append("\n")
        }
        if !cleaned.isEmpty {
            cleaned.append("\n")
        }
        cleaned += blocks.joined(separator: "\n\n")
        if !cleaned.hasSuffix("\n") { cleaned.append("\n") }
        return cleaned
    }

    private static func isTraecliTomlHookGroupHeader(_ trimmed: String) -> Bool {
        // Top-level event group only — not nested `[[hooks.Event.hooks]]`.
        trimmed.range(of: #"^\[\[hooks\.[A-Za-z0-9_]+\]\]$"#, options: .regularExpression) != nil
    }

    private static func isTraecliTomlNonHookTableHeader(_ trimmed: String) -> Bool {
        guard trimmed.hasPrefix("[") else { return false }
        // Nested hook tables stay inside the current group.
        if trimmed.hasPrefix("[[hooks.") || trimmed.hasPrefix("[hooks.") {
            return false
        }
        return trimmed.hasPrefix("[[") || trimmed.hasPrefix("[")
    }

    /// Ensure `[features] hooks = true` so traex actually fires hook events.
    private static func ensureTraecliTomlHooksFeatureEnabled(_ contents: String) -> String {
        var text = contents
        let hooksTruePattern = #"(?m)^\s*hooks\s*=\s*true\s*(#.*)?$"#
        if text.range(of: hooksTruePattern, options: .regularExpression) != nil {
            return text
        }
        let hooksFalsePattern = #"(?m)^\s*hooks\s*=\s*false\s*(#.*)?$"#
        if text.range(of: hooksFalsePattern, options: .regularExpression) != nil {
            return text.replacingOccurrences(
                of: hooksFalsePattern,
                with: "hooks = true",
                options: .regularExpression
            )
        }
        var lines = text.components(separatedBy: "\n")
        if let featIdx = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "[features]" }) {
            lines.insert("hooks = true", at: featIdx + 1)
        } else {
            if !(lines.last ?? "").isEmpty { lines.append("") }
            lines.append("[features]")
            lines.append("hooks = true")
        }
        return lines.joined(separator: "\n")
    }

    @discardableResult
    private static func installTraecliHooks(fm: FileManager) -> Bool {
        let configDir = (traecliConfigPath as NSString).deletingLastPathComponent
        guard fm.fileExists(atPath: configDir) else { return true }

        // Drop legacy YAML managed hooks so Settings doesn't look "installed"
        // against a file traex no longer reads.
        if fm.fileExists(atPath: traecliLegacyYamlPath),
           let yaml = try? String(contentsOfFile: traecliLegacyYamlPath, encoding: .utf8) {
            let cleanedYaml = removeManagedTraecliHooksLegacy(from: yaml, source: "traecli")
            if cleanedYaml != yaml, let data = cleanedYaml.data(using: .utf8) {
                try? data.write(to: URL(fileURLWithPath: traecliLegacyYamlPath), options: .atomic)
            }
        }

        var original = ""
        if fm.fileExists(atPath: traecliConfigPath) {
            guard let data = fm.contents(atPath: traecliConfigPath) else { return false }
            guard let decoded = String(data: data, encoding: .utf8) else { return false }
            original = decoded
        }

        let merged = mergeTraecliHooks(into: original)
        guard let data = merged.data(using: .utf8) else { return false }
        do {
            try data.write(to: URL(fileURLWithPath: traecliConfigPath), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private static func uninstallTraecliHooks(fm: FileManager) {
        if fm.fileExists(atPath: traecliConfigPath),
           let original = try? String(contentsOfFile: traecliConfigPath, encoding: .utf8) {
            let cleaned = removeManagedTraecliHooks(from: original, source: "traecli")
            if cleaned != original, let data = cleaned.data(using: .utf8) {
                try? data.write(to: URL(fileURLWithPath: traecliConfigPath), options: .atomic)
            }
        }
        // Also strip any leftover managed entries from the legacy YAML path.
        if fm.fileExists(atPath: traecliLegacyYamlPath),
           let yaml = try? String(contentsOfFile: traecliLegacyYamlPath, encoding: .utf8) {
            let cleanedYaml = removeManagedTraecliHooksLegacy(from: yaml, source: "traecli")
            if cleanedYaml != yaml, let data = cleanedYaml.data(using: .utf8) {
                try? data.write(to: URL(fileURLWithPath: traecliLegacyYamlPath), options: .atomic)
            }
        }
    }

    private static func isTraecliHooksInstalled(fm: FileManager) -> Bool {
        guard fm.fileExists(atPath: traecliConfigPath),
              let contents = try? String(contentsOfFile: traecliConfigPath, encoding: .utf8)
        else { return false }

        let normalized = contents.replacingOccurrences(of: "\r\n", with: "\n")
        return normalized.contains("adeck-bridge") && normalized.contains("--source traecli")
    }

    // MARK: - Hermes config.yaml (#226)
    //
    // Hermes (Nous Research) is NOT a Claude Code fork. It reads shell hooks from
    // ~/.hermes/config.yaml under a `hooks:` MAP whose keys are snake_case event
    // names and whose values are lists of { matcher?, command, timeout? }. This is
    // a different shape than TraeCli's TOML `[[hooks.Event]]` tables, so it
    // gets its own Yams-based merge/remove path.

    /// The bridge command we inject for Hermes hooks (path quoted if it has spaces).
    private static func hermesInjectedCommand() -> String {
        let quotedBridge = bridgeCommand.contains(" ") ? "\"\(bridgeCommand)\"" : bridgeCommand
        return "\(quotedBridge) --source hermes"
    }

    /// Command-identity check that tolerates tilde vs. absolute path and quoting,
    /// mirroring `isOurTraecliInjectedCommand` but for the Hermes source.
    private static func isOurHermesInjectedCommand(_ command: String) -> Bool {
        let normalized = normalizeTraecliCommandForCompare(command)
        for candidate in expectedTraecliCommandCandidates(source: "hermes") {
            if normalized == normalizeTraecliCommandForCompare(candidate) {
                return true
            }
        }
        return false
    }

    /// Build the `hooks:` map (event -> [ {command, timeout} ]) merged into any
    /// existing Hermes hooks map, dropping prior managed entries first.
    static func mergeHermesHooks(into contents: String) -> String {
        let normalized = contents.replacingOccurrences(of: "\r\n", with: "\n")
        let command = hermesInjectedCommand()

        var root: [String: Any] = [:]
        if !normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let loaded = try? Yams.load(yaml: normalized),
               let dict = asStringKeyedDict(loaded) {
                root = dict
            } else {
                // Never clobber an unparseable user file.
                return contents.hasSuffix("\n") ? contents : (contents + "\n")
            }
        }

        var hooks: [String: Any] = asStringKeyedDict(root["hooks"] ?? [:]) ?? [:]

        for (event, timeout, _) in defaultEvents(for: .hermes) {
            var entries: [Any] = (hooks[event] as? [Any]) ?? []
            entries.removeAll { item in
                guard let entry = asStringKeyedDict(item),
                      let cmd = entry["command"] as? String else { return false }
                return isOurHermesInjectedCommand(cmd)
            }
            let managed: [String: Any] = ["command": command, "timeout": timeout]
            entries.insert(managed, at: 0)
            hooks[event] = entries
        }

        root["hooks"] = hooks

        guard var dumped = try? Yams.dump(object: root) else {
            return contents.hasSuffix("\n") ? contents : (contents + "\n")
        }
        if !dumped.hasSuffix("\n") { dumped.append("\n") }
        return dumped
    }

    /// Remove only our managed entries from the Hermes hooks map; drop now-empty
    /// event keys and an emptied `hooks:` map so we don't leave noise behind.
    static func removeManagedHermesHooks(from contents: String) -> String {
        let normalized = contents.replacingOccurrences(of: "\r\n", with: "\n")
        if normalized.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return contents }

        guard let loaded = try? Yams.load(yaml: normalized),
              var root = asStringKeyedDict(loaded),
              var hooks = asStringKeyedDict(root["hooks"] ?? [:])
        else { return contents }

        var didRemove = false
        for (event, value) in hooks {
            guard let entries = value as? [Any] else { continue }
            let cleaned = entries.filter { item in
                guard let entry = asStringKeyedDict(item),
                      let cmd = entry["command"] as? String else { return true }
                if isOurHermesInjectedCommand(cmd) {
                    didRemove = true
                    return false
                }
                return true
            }
            if cleaned.isEmpty {
                hooks.removeValue(forKey: event)
            } else {
                hooks[event] = cleaned
            }
        }

        guard didRemove else { return contents }

        if hooks.isEmpty {
            root.removeValue(forKey: "hooks")
        } else {
            root["hooks"] = hooks
        }

        guard var dumped = try? Yams.dump(object: root) else { return contents }
        if !dumped.hasSuffix("\n") { dumped.append("\n") }
        return dumped
    }

    @discardableResult
    private static func installHermesHooks(fm: FileManager) -> Bool {
        let configDir = (hermesConfigPath as NSString).deletingLastPathComponent
        // Only write when Hermes is actually present on this machine.
        guard fm.fileExists(atPath: configDir) else { return true }

        var original = ""
        if fm.fileExists(atPath: hermesConfigPath) {
            guard let data = fm.contents(atPath: hermesConfigPath) else { return false }
            // Never clobber existing file contents if decoding fails.
            guard let decoded = String(data: data, encoding: .utf8) else { return false }
            original = decoded
        }

        let merged = mergeHermesHooks(into: original)
        guard let data = merged.data(using: .utf8) else { return false }
        do {
            try data.write(to: URL(fileURLWithPath: hermesConfigPath), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private static func uninstallHermesHooks(fm: FileManager) {
        guard fm.fileExists(atPath: hermesConfigPath),
              let original = try? String(contentsOfFile: hermesConfigPath, encoding: .utf8)
        else { return }

        let cleaned = removeManagedHermesHooks(from: original)
        guard cleaned != original, let data = cleaned.data(using: .utf8) else { return }
        try? data.write(to: URL(fileURLWithPath: hermesConfigPath), options: .atomic)
    }

    private static func isHermesHooksInstalled(fm: FileManager) -> Bool {
        guard fm.fileExists(atPath: hermesConfigPath),
              let contents = try? String(contentsOfFile: hermesConfigPath, encoding: .utf8)
        else { return false }

        let normalized = contents.replacingOccurrences(of: "\r\n", with: "\n")
        return removeManagedHermesHooks(from: normalized) != normalized
    }

    // MARK: - Codex config.toml

    /// Ensure hooks = true under [features] in $CODEX_HOME/config.toml
    /// (or ~/.codex/config.toml when unset) so Codex actually fires hook events.
    @discardableResult
    static func enableCodexHooksConfig(fm: FileManager) -> Bool {
        let configPath = codexHome() + "/config.toml"
        try? fm.createDirectory(
            atPath: (configPath as NSString).deletingLastPathComponent,
            withIntermediateDirectories: true
        )
        var contents = ""
        if fm.fileExists(atPath: configPath) {
            contents = (try? String(contentsOfFile: configPath, encoding: .utf8)) ?? ""
        }

        let currentHooksPattern = #"(?m)^\s*hooks\s*=\s*(true|false)\s*(#.*)?$"#
        let hooksTruePattern = #"(?m)^\s*hooks\s*=\s*true\s*(#.*)?$"#
        let hooksFalsePattern = #"(?m)^\s*hooks\s*=\s*false\s*(#.*)?$"#
        let legacyHooksPattern = #"(?m)^\s*codex_hooks\s*=\s*(true|false)\s*(#.*)?$"#
        let hasCurrentHooks = contents.range(of: currentHooksPattern, options: .regularExpression) != nil
        let hasLegacyHooks = contents.range(of: legacyHooksPattern, options: .regularExpression) != nil

        // Remove the retired feature name used by older Codex releases. If the
        // current flag is absent, turn the legacy flag into the current one.
        if hasLegacyHooks {
            contents = contents.replacingOccurrences(
                of: legacyHooksPattern,
                with: hasCurrentHooks ? "" : "hooks = true",
                options: .regularExpression
            )
        }

        // Already set to true (non-commented) — don't touch beyond legacy cleanup.
        if contents.range(of: hooksTruePattern, options: .regularExpression) != nil {
            if hasLegacyHooks {
                return fm.createFile(atPath: configPath, contents: contents.data(using: .utf8))
            }
            return true
        }

        // Set to false (non-commented) — flip it to true in place.
        if contents.range(of: hooksFalsePattern, options: .regularExpression) != nil {
            contents = contents.replacingOccurrences(
                of: hooksFalsePattern,
                with: "hooks = true",
                options: .regularExpression
            )
            return fm.createFile(atPath: configPath, contents: contents.data(using: .utf8))
        }

        // Not present — insert into [features] section or create it
        var lines = contents.components(separatedBy: "\n")
        if let featIdx = lines.firstIndex(where: { $0.trimmingCharacters(in: .whitespaces) == "[features]" }) {
            // Insert after [features] line
            lines.insert("hooks = true", at: featIdx + 1)
        } else {
            // No [features] section — append one
            if !(lines.last ?? "").isEmpty { lines.append("") }
            lines.append("[features]")
            lines.append("hooks = true")
        }
        let result = lines.joined(separator: "\n")
        return fm.createFile(atPath: configPath, contents: result.data(using: .utf8))
    }

    // MARK: - Cursor cli-config.json

    private static func cursorHome() -> String {
        NSHomeDirectory() + "/.cursor"
    }

    /// Ensure `display.showStatusIndicators = true` in `~/.cursor/cli-config.json`
    /// so Cursor CLI emits its native terminal title status indicators.
    ///
    /// Only edits an existing, valid JSON object file via minimal-diff write so
    /// we never synthesize a partial file that could fail Cursor's schema check
    /// or disturb unrelated user settings.
    @discardableResult
    static func enableCursorStatusIndicatorsConfig(
        fm: FileManager = .default,
        configPath: String? = nil
    ) -> Bool {
        let path = configPath ?? (cursorHome() + "/cli-config.json")
        guard fm.fileExists(atPath: path),
              let data = fm.contents(atPath: path),
              let originalText = String(data: data, encoding: .utf8),
              !originalText.isEmpty else {
            return false
        }

        let stripped = stripJSONComments(originalText)
        guard let strippedData = stripped.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: strippedData) as? [String: Any] else {
            return false
        }

        var display: [String: Any]
        if let existingDisplay = parsed["display"] {
            guard let displayDict = existingDisplay as? [String: Any] else {
                return false
            }
            if displayDict["showStatusIndicators"] as? Bool == true {
                return true
            }
            display = displayDict
        } else {
            display = [:]
        }

        display["showStatusIndicators"] = true
        guard let merged = JSONMinimalEditor.setTopLevelValue(
            in: originalText,
            key: "display",
            value: display
        ) else {
            return false
        }

        do {
            try Data(merged.utf8).write(to: URL(fileURLWithPath: path), options: .atomic)
            return true
        } catch {
            return false
        }
    }

    // MARK: - Kimi Code CLI (TOML hooks)

    internal static func installKimiHooks(cli: CLIConfig, fm: FileManager) -> Bool {
        let path = cli.fullPath
        var contents = ""
        if fm.fileExists(atPath: path) {
            contents = (try? String(contentsOfFile: path, encoding: .utf8)) ?? ""
        }

        contents = removeKimiHooks(from: contents)
        // Comment out legacy scalar `hooks = ...` assignments that conflict with TOML array-of-tables
        // so they can be restored on uninstall instead of being permanently lost.
        contents = contents
            .components(separatedBy: "\n")
            .map { line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.hasPrefix("hooks =") {
                    return "# [Adeck] commented out legacy scalar hooks to avoid TOML conflict\n# \(line)"
                }
                return line
            }
            .joined(separator: "\n")

        let quotedBridge = bridgeCommand.rangeOfCharacter(from: .whitespacesAndNewlines) != nil
            ? "\"\(bridgeCommand)\""
            : bridgeCommand
        let baseCommand = "\(quotedBridge) --source \(cli.source)"

        var hookBlocks: [String] = []
        for (event, timeout, _) in cli.events {
            var block = "[[hooks]]\nevent = \"\(event)\"\ncommand = \"\(baseCommand)\"\ntimeout = \(timeout)"
            if event == "PreToolUse" || event == "PostToolUse" || event == "PostToolUseFailure" {
                block += "\nmatcher = \".*\""
            }
            hookBlocks.append(block)
        }

        if !contents.isEmpty && !contents.hasSuffix("\n") {
            contents += "\n"
        }
        if !contents.isEmpty {
            contents += "\n"
        }
        contents += hookBlocks.joined(separator: "\n\n") + "\n"

        return fm.createFile(atPath: path, contents: contents.data(using: .utf8))
    }

    static func removeKimiHooks(from contents: String) -> String {
        let lines = contents.components(separatedBy: "\n")
        var result: [String] = []
        var i = 0
        while i < lines.count {
            let line = lines[i]
            if line.trimmingCharacters(in: .whitespaces) == "[[hooks]]" {
                var blockLines: [String] = [line]
                var j = i + 1
                while j < lines.count {
                    let nextLine = lines[j]
                    let trimmed = nextLine.trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix("[[") || trimmed.hasPrefix("[") {
                        break
                    }
                    blockLines.append(nextLine)
                    j += 1
                }
                let blockText = blockLines.joined(separator: "\n")
                if !blockText.contains("adeck-bridge") {
                    result.append(contentsOf: blockLines)
                }
                i = j
            } else {
                result.append(line)
                i += 1
            }
        }
        // Trim trailing blank lines
        while let last = result.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
            result.removeLast()
        }
        return result.joined(separator: "\n")
    }

    private static func isKimiHooksInstalled(cli: CLIConfig, fm: FileManager) -> Bool {
        guard fm.fileExists(atPath: cli.fullPath),
              let data = fm.contents(atPath: cli.fullPath),
              let contents = String(data: data, encoding: .utf8) else { return false }

        return cli.events.allSatisfy { (event, _, _) in
            contentsContainsKimiHook(contents, event: event)
        }
    }

    static func contentsContainsKimiHook(_ contents: String, event: String) -> Bool {
        let lines = contents.components(separatedBy: "\n")
        var inHookBlock = false
        var currentEvent: String?
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed == "[[hooks]]" {
                inHookBlock = true
                currentEvent = nil
                continue
            }
            if inHookBlock && (trimmed.hasPrefix("[[") || trimmed.hasPrefix("[")) {
                inHookBlock = false
                currentEvent = nil
                continue
            }
            if inHookBlock {
                if trimmed.hasPrefix("event = ") {
                    let val = trimmed.dropFirst("event = ".count)
                        .trimmingCharacters(in: .whitespaces)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                    currentEvent = val
                }
                if currentEvent == event && trimmed.contains("adeck-bridge") {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - Uninstall (generic)

    internal static func uninstallHooks(cli: CLIConfig, fm: FileManager) {
        if cli.format == .cline {
            return
        }
        if cli.format == .kimi {
            guard fm.fileExists(atPath: cli.fullPath),
                  let data = fm.contents(atPath: cli.fullPath),
                  var contents = String(data: data, encoding: .utf8) else { return }
            contents = removeKimiHooks(from: contents)

            // Restore commented-out legacy scalar hooks
            let lines = contents.components(separatedBy: "\n")
            var restored: [String] = []
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed == "# [Adeck] commented out legacy scalar hooks to avoid TOML conflict" {
                    continue
                }
                if trimmed.range(of: #"^#\s*hooks\s*="#, options: .regularExpression) != nil {
                    restored.append(line.replacingOccurrences(of: #"^#\s*"#, with: "", options: .regularExpression))
                } else {
                    restored.append(line)
                }
            }
            while let last = restored.last, last.trimmingCharacters(in: .whitespaces).isEmpty {
                restored.removeLast()
            }
            contents = restored.joined(separator: "\n")

            fm.createFile(atPath: cli.fullPath, contents: contents.data(using: .utf8))
            return
        }

        guard let root = parseJSONFile(at: cli.fullPath, fm: fm),
              var hooks = root[cli.configKey] as? [String: Any],
              let originalText = fm.contents(atPath: cli.fullPath).flatMap({ String(data: $0, encoding: .utf8) })
        else { return }

        hooks = removeManagedHookEntries(from: hooks)

        let merged: String?
        if hooks.isEmpty {
            merged = JSONMinimalEditor.deleteTopLevelKey(in: originalText, key: cli.configKey)
        } else {
            merged = JSONMinimalEditor.setTopLevelValue(
                in: originalText,
                key: cli.configKey,
                value: hooks,
                escapeCommentSequencesInStrings: cli.source == "cursor"
            )
        }
        if let merged, let data = merged.data(using: .utf8) {
            fm.createFile(atPath: cli.fullPath, contents: data)
        }
    }

    // MARK: - Detection helpers

    static func removeManagedHookEntries(from hooks: [String: Any]) -> [String: Any] {
        var cleaned = hooks
        for (event, value) in cleaned {
            guard var entries = value as? [[String: Any]] else { continue }
            entries.removeAll { containsOurHook($0) }
            if entries.isEmpty {
                cleaned.removeValue(forKey: event)
            } else {
                cleaned[event] = entries
            }
        }
        return cleaned
    }

    private static func isHooksInstalled(for cli: CLIConfig, fm: FileManager) -> Bool {
        if cli.format == .kimi {
            return isKimiHooksInstalled(cli: cli, fm: fm)
        }

        guard let root = parseJSONFile(at: cli.fullPath, fm: fm),
              let hooks = root[cli.configKey] as? [String: Any] else { return false }
        // Check that ALL version-compatible required events have our hook installed.
        let requiredEvents = compatibleEvents(for: cli)
        let allPresent = requiredEvents.allSatisfy { (event, _, _) in
            guard let entries = hooks[event] as? [[String: Any]] else { return false }
            return entries.contains { containsOurHook($0) }
        }
        guard allPresent else { return false }
        // Also check for stale "async" keys or invalid Cursor hook entries that need cleanup
        if hasStaleAsyncKey(hooks) { return false }
        if cli.source == "cursor", hasStaleCursorHookConfig(root: root, hooks: hooks) {
            return false
        }
        if cli.format == .antigravityNamed, hasStaleAntigravityHookConfig(hooks: hooks) {
            return false
        }
        return true
    }

    /// Detect legacy Antigravity `hooks.json` entries where flat events
    /// (`SessionStart`, `PreInvocation`, `PostInvocation`, `Stop`) were wrapped
    /// in a `{"hooks": [...]}` object instead of flat handler objects.
    static func hasStaleAntigravityHookConfig(hooks: [String: Any]) -> Bool {
        let flatEvents = ["SessionStart", "PreInvocation", "PostInvocation", "Stop"]
        for event in flatEvents {
            guard let entries = hooks[event] as? [[String: Any]] else { continue }
            if entries.contains(where: { $0["hooks"] != nil && containsOurHook($0) }) {
                return true
            }
        }
        return false
    }

    /// #182: tell apart a user who intentionally kept only some hook events
    /// from a config that was never installed, fully wiped, or corrupted.
    /// Returns true when at least one of our hook entries is present and
    /// nothing stale needs rewriting — meaning verifyAndRepair should leave the
    /// (incomplete) config untouched instead of re-adding the removed events.
    static func shouldPreservePartialHooks(hooks: [String: Any], events: [(String, Int, Bool)]) -> Bool {
        if hasStaleAsyncKey(hooks) { return false }
        return events.contains { (event, _, _) in
            guard let entries = hooks[event] as? [[String: Any]] else { return false }
            return entries.contains { containsOurHook($0) }
        }
    }

    private static func shouldPreservePartialHooks(for cli: CLIConfig, fm: FileManager) -> Bool {
        // Kimi stores hooks in TOML with its own all-or-nothing detection.
        if cli.format == .kimi { return false }
        guard let root = parseJSONFile(at: cli.fullPath, fm: fm),
              let hooks = root[cli.configKey] as? [String: Any] else { return false }
        if cli.source == "cursor", hasStaleCursorHookConfig(root: root, hooks: hooks) {
            return false
        }
        return shouldPreservePartialHooks(hooks: hooks, events: cli.events)
    }

    /// Detect legacy hook entries with invalid "async" key
    private static func hasStaleAsyncKey(_ hooks: [String: Any]) -> Bool {
        for (_, value) in hooks {
            guard let entries = value as? [[String: Any]] else { continue }
            for entry in entries where containsOurHook(entry) {
                if let hookList = entry["hooks"] as? [[String: Any]] {
                    if hookList.contains(where: { $0["async"] != nil }) { return true }
                }
            }
        }
        return false
    }

    /// Legacy hook keys written by older Adeck versions that Cursor's strict
    /// `hooks.json` schema validator rejects (discarding the entire file,
    /// including `stop`, when any unknown key is present).
    private static let legacyInvalidCursorHookKeys: Set<String> = [
        "afterEdit",
        "beforeEditFile",
    ]

    /// Detect legacy invalid Cursor hook keys, dead `+agent-hook` commands, or
    /// missing `"version"` so `verifyAndRepairHooks` automatically repairs
    /// broken `~/.cursor/hooks.json` files on launch.
    static func hasStaleCursorHookConfig(root: [String: Any], hooks: [String: Any]) -> Bool {
        if root["version"] == nil { return true }
        for (key, value) in hooks {
            if legacyInvalidCursorHookKeys.contains(key) { return true }
            guard let entries = value as? [[String: Any]] else { continue }
            for entry in entries {
                if let cmd = entry["command"] as? String, cmd.contains("+agent-hook") {
                    return true
                }
            }
        }
        return false
    }

    /// Remove dead legacy Adeck `+agent-hook` entries and known invalid Cursor
    /// hook keys so Cursor's `hooks.json` validator accepts `userHooks` (and
    /// actually runs `stop`, `beforeSubmitPrompt`, and `afterAgentResponse`).
    static func sanitizeCursorHooks(_ hooks: [String: Any]) -> [String: Any] {
        var cleaned: [String: Any] = [:]
        for (key, value) in hooks {
            if legacyInvalidCursorHookKeys.contains(key) {
                continue
            }
            guard var entries = value as? [[String: Any]] else {
                cleaned[key] = value
                continue
            }
            let originalCount = entries.count
            entries.removeAll { entry in
                guard let cmd = entry["command"] as? String else { return false }
                return cmd.contains("+agent-hook")
            }
            if entries.isEmpty && originalCount > 0 {
                continue
            }
            cleaned[key] = entries
        }
        return cleaned
    }

    /// Check if a hook entry contains our hook command
    private static func containsOurHook(_ entry: [String: Any]) -> Bool {
        // Claude/nested format: entry.hooks[].command
        if let hookList = entry["hooks"] as? [[String: Any]] {
            return hookList.contains {
                let cmd = $0["command"] as? String ?? ""
                return HookId.isOurs(cmd)
            }
        }
        // Flat format: entry.command
        if let cmd = entry["command"] as? String, HookId.isOurs(cmd) { return true }
        // Copilot format: entry.bash
        if let cmd = entry["bash"] as? String, HookId.isOurs(cmd) { return true }
        return false
    }

    // MARK: - Bridge & Hook Script

    private static func installHookScript(fm: FileManager) {
        try? fm.createDirectory(atPath: adeckDir, withIntermediateDirectories: true)
        let needsUpdate: Bool
        if fm.fileExists(atPath: hookScriptPath) {
            if let existing = fm.contents(atPath: hookScriptPath),
               let str = String(data: existing, encoding: .utf8) {
                // Update if script doesn't contain bridge dispatcher OR version is outdated
                let hasCurrentVersion = str.contains("# Adeck hook v\(hookScriptVersion)")
                needsUpdate = !hasCurrentVersion
            } else {
                needsUpdate = true
            }
        } else {
            needsUpdate = true
        }
        if needsUpdate {
            fm.createFile(atPath: hookScriptPath, contents: Data(hookScript.utf8))
            chmod(hookScriptPath, 0o755)
        }
    }

    private static func installBridgeBinary(fm: FileManager) {
        guard let execPath = Bundle.main.executablePath else { return }
        let execDir = (execPath as NSString).deletingLastPathComponent
        let contentsDir = (execDir as NSString).deletingLastPathComponent
        // Prefer the unified multi-call `adeck-daemon` binary (fast-paths `adeck-bridge*`
        // invocations synchronously before initializing Tokio); fall back to legacy paths
        // only if running in a test bundle without `adeck-daemon`.
        var srcPath = execDir + "/adeck-daemon"
        if !fm.fileExists(atPath: srcPath) { srcPath = contentsDir + "/Helpers/adeck-bridge" }
        if !fm.fileExists(atPath: srcPath) { srcPath = execDir + "/adeck-bridge" }
        guard fm.fileExists(atPath: srcPath) else { return }
        installBridgeBinary(from: srcPath, fm: fm)
    }

    static func installBridgeBinary(
        from srcPath: String,
        homeDirectory: String = NSHomeDirectory(),
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        fm: FileManager = .default
    ) {
        guard fm.fileExists(atPath: srcPath) else { return }
        let dirPath = "\(homeDirectory)/.adeck"
        try? fm.createDirectory(atPath: dirPath, withIntermediateDirectories: true)

        let targetPath = SocketPath.bridgeBinaryPath(
            homeDirectory: homeDirectory,
            bundleIdentifier: bundleIdentifier
        )
        atomicInstallExecutable(from: srcPath, to: targetPath, fm: fm)

        // On Debug-only developer machines where Release has never installed
        // the shared entry-point binary, seed `~/.adeck/adeck-bridge`
        // once without ever overwriting an existing Release-owned binary.
        if SocketPath.isDebugBundleIdentifier(bundleIdentifier) {
            let sharedEntryPath = SocketPath.bridgeBinaryPath(
                homeDirectory: homeDirectory,
                bundleIdentifier: "dev.adeck.mac"
            )
            if !fm.fileExists(atPath: sharedEntryPath) {
                atomicInstallExecutable(from: srcPath, to: sharedEntryPath, fm: fm)
            }
        }
    }

    private static func atomicInstallExecutable(
        from srcPath: String,
        to destPath: String,
        fm: FileManager
    ) {
        if fm.fileExists(atPath: destPath),
           fm.contentsEqual(atPath: srcPath, andPath: destPath) {
            chmod(destPath, 0o755)
            stripQuarantine(destPath)
            return
        }

        // Atomic replace: copy to temp file first, then rename (overwrites atomically)
        let tmpPath = destPath + ".tmp.\(ProcessInfo.processInfo.processIdentifier).\(UUID().uuidString.prefix(8))"
        defer { try? fm.removeItem(atPath: tmpPath) }
        do {
            try? fm.removeItem(atPath: tmpPath)
            try fm.copyItem(atPath: srcPath, toPath: tmpPath)
            chmod(tmpPath, 0o755)
            // Strip quarantine xattr so Gatekeeper won't block the binary
            stripQuarantine(tmpPath)
            _ = try fm.replaceItemAt(URL(fileURLWithPath: destPath), withItemAt: URL(fileURLWithPath: tmpPath))
        } catch {
            // replaceItemAt fails if destination doesn't exist yet — fall back to rename
            try? fm.moveItem(atPath: tmpPath, toPath: destPath)
            chmod(destPath, 0o755)
        }
        // Ensure final binary is free of quarantine (covers both paths above)
        stripQuarantine(destPath)
    }

    /// Remove com.apple.quarantine xattr so Gatekeeper won't block the binary.
    /// Copied binaries inherit quarantine from the source app bundle.
    private static func stripQuarantine(_ path: String) {
        removexattr(path, "com.apple.quarantine", 0)
    }

    // MARK: - OpenCode Plugin

    /// The JS plugin source — embedded as resource or bundled alongside
    private static func opencodePluginSource() -> String? {
        // Try SPM resource bundle (where build actually places it)
        if let url = Bundle.appModule.url(forResource: "adeck-opencode", withExtension: "js", subdirectory: "Resources"),
           let src = try? String(contentsOf: url) { return src }
        // Fallback: try without subdirectory
        if let url = Bundle.appModule.url(forResource: "adeck-opencode", withExtension: "js"),
           let src = try? String(contentsOf: url) { return src }
        return nil
    }

    // MARK: - pi Extension

    /// Current pi extension version — bump when adeck-pi.ts changes.
    private static let piExtensionVersion = "v3"

    private static func piExtensionSource() -> String? {
        if let url = Bundle.appModule.url(forResource: "adeck-pi", withExtension: "ts", subdirectory: "Resources"),
           let src = try? String(contentsOf: url) { return src }
        if let url = Bundle.appModule.url(forResource: "adeck-pi", withExtension: "ts"),
           let src = try? String(contentsOf: url) { return src }
        return nil
    }

    @discardableResult
    static func installPiExtension(
        piAgentDir: String = piAgentDir,
        piExtensionDir: String = piExtensionDir,
        piExtensionPath: String = piExtensionPath,
        fm: FileManager
    ) -> Bool {
        guard fm.fileExists(atPath: piAgentDir) else { return true }
        guard let source = piExtensionSource() else { return false }
        try? fm.createDirectory(atPath: piExtensionDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: piExtensionPath) { try? fm.removeItem(atPath: piExtensionPath) }
        return fm.createFile(atPath: piExtensionPath, contents: Data(source.utf8))
    }

    static func uninstallPiExtension(
        piExtensionPath: String = piExtensionPath,
        fm: FileManager
    ) {
        guard fm.fileExists(atPath: piExtensionPath),
              let data = fm.contents(atPath: piExtensionPath),
              let content = String(data: data, encoding: .utf8),
              content.contains("Adeck pi extension")
        else { return }
        try? fm.removeItem(atPath: piExtensionPath)
    }

    static func isPiExtensionInstalled(
        piExtensionPath: String = piExtensionPath,
        fm: FileManager
    ) -> Bool {
        guard fm.fileExists(atPath: piExtensionPath),
              let data = fm.contents(atPath: piExtensionPath),
              let content = String(data: data, encoding: .utf8)
        else { return false }
        return content.contains("Adeck pi extension")
            && content.contains("// version: \(piExtensionVersion)")
    }

    private static func ompExtensionSource() -> String? {
        if let url = Bundle.appModule.url(forResource: "adeck-omp", withExtension: "ts", subdirectory: "Resources"),
           let src = try? String(contentsOf: url) { return src }
        if let url = Bundle.appModule.url(forResource: "adeck-omp", withExtension: "ts"),
           let src = try? String(contentsOf: url) { return src }
        return nil
    }

    @discardableResult
    static func installOmpExtension(
        ompAgentDir: String = ompAgentDir,
        ompExtensionDir: String = ompExtensionDir,
        ompExtensionPath: String = ompExtensionPath,
        fm: FileManager
    ) -> Bool {
        guard fm.fileExists(atPath: ompAgentDir) else { return true }
        guard let source = ompExtensionSource() else { return false }
        try? fm.createDirectory(atPath: ompExtensionDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: ompExtensionPath) { try? fm.removeItem(atPath: ompExtensionPath) }
        return fm.createFile(atPath: ompExtensionPath, contents: Data(source.utf8))
    }

    static func uninstallOmpExtension(
        ompExtensionPath: String = ompExtensionPath,
        fm: FileManager
    ) {
        uninstallPiExtension(piExtensionPath: ompExtensionPath, fm: fm)
    }

    static func isOmpExtensionInstalled(
        ompExtensionPath: String = ompExtensionPath,
        fm: FileManager
    ) -> Bool {
        isPiExtensionInstalled(piExtensionPath: ompExtensionPath, fm: fm)
    }

    // MARK: - Sourcegraph Amp Plugin

    /// Current Amp plugin version — bump when adeck-amp.ts changes.
    private static let ampPluginVersion = "v1"

    private static func ampPluginSource() -> String? {
        if let url = Bundle.appModule.url(forResource: "adeck-amp", withExtension: "ts", subdirectory: "Resources"),
           let src = try? String(contentsOf: url) { return src }
        if let url = Bundle.appModule.url(forResource: "adeck-amp", withExtension: "ts"),
           let src = try? String(contentsOf: url) { return src }
        return nil
    }

    @discardableResult
    static func installAmpPlugin(
        ampConfigDir: String = ampConfigDir,
        ampPluginDir: String = ampPluginDir,
        ampPluginPath: String = ampPluginPath,
        fm: FileManager
    ) -> Bool {
        let hasPresence = fm.fileExists(atPath: ampConfigDir)
            || fm.fileExists(atPath: NSHomeDirectory() + "/.amp")
            || detectCLIInstalled(source: "amp", fileManager: fm)
        guard hasPresence else { return true }
        guard let source = ampPluginSource() else { return false }
        try? fm.createDirectory(atPath: ampPluginDir, withIntermediateDirectories: true)
        if fm.fileExists(atPath: ampPluginPath) { try? fm.removeItem(atPath: ampPluginPath) }
        return fm.createFile(atPath: ampPluginPath, contents: Data(source.utf8))
    }

    static func uninstallAmpPlugin(
        ampPluginPath: String = ampPluginPath,
        fm: FileManager
    ) {
        guard fm.fileExists(atPath: ampPluginPath),
              let data = fm.contents(atPath: ampPluginPath),
              let content = String(data: data, encoding: .utf8),
              content.contains("Adeck Amp plugin")
        else { return }
        try? fm.removeItem(atPath: ampPluginPath)
    }

    static func isAmpPluginInstalled(
        ampPluginPath: String = ampPluginPath,
        fm: FileManager
    ) -> Bool {
        guard fm.fileExists(atPath: ampPluginPath),
              let data = fm.contents(atPath: ampPluginPath),
              let content = String(data: data, encoding: .utf8)
        else { return false }
        return content.contains("Adeck Amp plugin")
            && content.contains("// version: \(ampPluginVersion)")
    }

    /// Merge our plugin reference into an opencode.json file's contents.
    ///
    /// Returns the new file contents to write, or `nil` when the original contents
    /// are present but unparseable / not a JSON object — in that case the caller
    /// MUST NOT overwrite the file (see issue #89). Uses minimal-diff editing so
    /// user comments, key order, and whitespace are preserved (#105/#106).
    static func mergeOpencodePluginRef(
        originalContents: String?,
        pluginRef: String,
        identifier: String
    ) -> String? {
        // Brand-new file — emit a minimal canonical document.
        guard let contents = originalContents, !contents.isEmpty else {
            let config: [String: Any] = [
                "$schema": "https://opencode.ai/config.json",
                "plugin": [pluginRef],
            ]
            guard let data = try? JSONSerialization.data(
                withJSONObject: config,
                options: [.prettyPrinted, .withoutEscapingSlashes]
            ), var merged = String(data: data, encoding: .utf8) else { return nil }
            if !merged.hasSuffix("\n") { merged += "\n" }
            return merged
        }

        // Verify parseable and dedup plugin entries against the parsed view.
        let stripped = stripJSONComments(contents)
        guard let data = stripped.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        var plugins = parsed["plugin"] as? [String] ?? []
        plugins.removeAll { $0.contains(identifier) }
        plugins.append(pluginRef)

        // Replace the plugin array in-place, preserving surrounding text exactly.
        guard var merged = JSONMinimalEditor.setTopLevelValue(in: contents, key: "plugin", value: plugins) else {
            return nil
        }
        // Add $schema if missing — minimal-diff insertion at end of object.
        if parsed["$schema"] == nil {
            guard let withSchema = JSONMinimalEditor.setTopLevelValue(
                in: merged, key: "$schema", value: "https://opencode.ai/config.json"
            ) else { return merged }
            merged = withSchema
        }
        return merged
    }

    /// Remove our plugin reference from an opencode.json file's contents.
    ///
    /// Returns the new file contents to write, or `nil` when the file is absent,
    /// unparseable, or does not currently reference us (nothing to do).
    static func removeOpencodePluginRef(
        originalContents: String?,
        identifier: String
    ) -> String? {
        guard let contents = originalContents else { return nil }
        let stripped = stripJSONComments(contents)
        guard let data = stripped.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        guard var plugins = parsed["plugin"] as? [String],
              plugins.contains(where: { $0.contains(identifier) }) else {
            return nil
        }
        plugins.removeAll { $0.contains(identifier) }
        if plugins.isEmpty {
            return JSONMinimalEditor.deleteTopLevelKey(in: contents, key: "plugin")
        }
        return JSONMinimalEditor.setTopLevelValue(in: contents, key: "plugin", value: plugins)
    }

    @discardableResult
    private static func installOpencodePlugin(fm: FileManager) -> Bool {
        // Only install if opencode config dir exists
        let configDir = (opencodeConfigPath as NSString).deletingLastPathComponent
        guard fm.fileExists(atPath: configDir) else { return true } // not installed, skip silently

        // Write plugin JS
        guard let source = opencodePluginSource() else { return false }
        try? fm.createDirectory(atPath: opencodePluginDir, withIntermediateDirectories: true)
        guard fm.createFile(atPath: opencodePluginPath, contents: Data(source.utf8)) else { return false }

        // Pick the registration target. Order: .jsonc (OpenCode-recommended)
        // when present, else .json. We never create .json when the user
        // already has .jsonc — see issue #132.
        let pluginRef = "file://\(opencodePluginPath)"
        let targetPath: String = fm.fileExists(atPath: opencodeConfigPathJsonc)
            ? opencodeConfigPathJsonc
            : opencodeConfigPathNew
        let originalContents: String? = fm.contents(atPath: targetPath)
            .flatMap { String(data: $0, encoding: .utf8) }

        guard let merged = mergeOpencodePluginRef(
            originalContents: originalContents,
            pluginRef: pluginRef,
            identifier: HookId.opencodePluginIdentifier
        ) else {
            // Existing config is unparseable — refuse to overwrite user data.
            // Plugin JS is staged; the config file stays untouched until the user fixes it.
            return false
        }

        if let original = originalContents, !original.isEmpty {
            backupOpencodeConfig(at: targetPath, original: original, fm: fm)
        }
        fm.createFile(atPath: targetPath, contents: Data(merged.utf8))

        // Clean up legacy config.json registration to prevent double-load.
        if let legacyContents = fm.contents(atPath: opencodeConfigPath)
            .flatMap({ String(data: $0, encoding: .utf8) }),
           let cleaned = removeOpencodePluginRef(originalContents: legacyContents, identifier: HookId.opencodePluginIdentifier) {
            backupOpencodeConfig(at: opencodeConfigPath, original: legacyContents, fm: fm)
            fm.createFile(atPath: opencodeConfigPath, contents: Data(cleaned.utf8))
        }
        return true
    }

    private static func uninstallOpencodePlugin(fm: FileManager) {
        try? fm.removeItem(atPath: opencodePluginPath)
        for configPath in [opencodeConfigPathJsonc, opencodeConfigPathNew, opencodeConfigPath] {
            guard let contents = fm.contents(atPath: configPath)
                .flatMap({ String(data: $0, encoding: .utf8) }),
                  let cleaned = removeOpencodePluginRef(originalContents: contents, identifier: HookId.opencodePluginIdentifier)
            else { continue }
            backupOpencodeConfig(at: configPath, original: contents, fm: fm)
            fm.createFile(atPath: configPath, contents: Data(cleaned.utf8))
        }
    }

    /// Write a timestamped backup next to the original config file the first
    /// time we mutate it. Subsequent writes skip backup if one already exists
    /// for the same path to avoid spamming the directory.
    private static func backupOpencodeConfig(at path: String, original: String, fm: FileManager) {
        let dir = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        // Skip if any previous adeck backup exists for this file.
        if let entries = try? fm.contentsOfDirectory(atPath: dir),
           entries.contains(where: { $0.hasPrefix(name + ".adeck.bak.") }) {
            return
        }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withYear, .withMonth, .withDay, .withTime]
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "")
        let backupPath = "\(path).adeck.bak.\(stamp)"
        fm.createFile(atPath: backupPath, contents: Data(original.utf8))
    }

    /// Current OpenCode plugin version — bump when adeck-opencode.js changes
    private static let opencodePluginVersion = "v7"

    private static func isOpencodePluginInstalled(fm: FileManager) -> Bool {
        guard fm.fileExists(atPath: opencodePluginPath) else { return false }
        // If any config file exists but is unparseable, treat plugin as installed
        // to avoid a repair loop that would clobber the user's JSON (#89).
        for configPath in [opencodeConfigPathJsonc, opencodeConfigPathNew, opencodeConfigPath] {
            guard fm.fileExists(atPath: configPath) else { continue }
            guard let data = fm.contents(atPath: configPath),
                  let stripped = String(data: data, encoding: .utf8).map(stripJSONComments),
                  let parsed = try? JSONSerialization.jsonObject(with: Data(stripped.utf8)) as? [String: Any] else {
                return true
            }
            if let plugins = parsed["plugin"] as? [String],
               plugins.contains(where: { $0.contains(HookId.opencodePluginIdentifier) }) {
                // Check version; outdated plugin triggers re-install.
                if let existing = fm.contents(atPath: opencodePluginPath),
                   let str = String(data: existing, encoding: .utf8) {
                    return str.contains("// version: \(opencodePluginVersion)")
                }
                return false
            }
        }
        return false
    }

    // MARK: - Agent Control CLI Skill

    static let agentControlSkillName = "adeck-control"
    static let agentControlSkillMarker = "<!-- managed-by: adeck -->"
    private static let agentControlSkillVersionPrefix = "<!-- adeck-skill-version:"

    /// Parses the monotonic integer version embedded in an Adeck-managed
    /// `SKILL.md` (`<!-- adeck-skill-version: N -->`), defaulting to `0` for
    /// legacy copies that predate version tagging.
    static func agentControlSkillVersion(in content: String) -> Int {
        guard let prefixRange = content.range(of: agentControlSkillVersionPrefix) else {
            return 0
        }
        let remainder = content[prefixRange.upperBound...]
        guard let endRange = remainder.range(of: "-->") else {
            return 0
        }
        let token = remainder[..<endRange.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return Int(token) ?? 0
    }

    static var agentControlSkillContent: String {
        if let url = Bundle.appModule.url(
            forResource: "adeck-control-SKILL",
            withExtension: "md",
            subdirectory: "Resources"
        ),
           let text = try? String(contentsOf: url, encoding: .utf8),
           !text.isEmpty {
            return text
        }
        if let url = Bundle.appModule.url(
            forResource: "adeck-control-SKILL",
            withExtension: "md"
        ),
           let text = try? String(contentsOf: url, encoding: .utf8),
           !text.isEmpty {
            return text
        }
        return ""
    }

    static func canonicalAgentControlSkillDir(homeDir: String = NSHomeDirectory()) -> String {
        URL(fileURLWithPath: homeDir)
            .appendingPathComponent(".adeck/skills", isDirectory: true)
            .appendingPathComponent(agentControlSkillName, isDirectory: true)
            .standardizedFileURL.path
    }

    private static func globalAgentsSkillLinkPath(homeDir: String) -> String {
        URL(fileURLWithPath: homeDir)
            .appendingPathComponent(".agents/skills", isDirectory: true)
            .appendingPathComponent(agentControlSkillName, isDirectory: true)
            .standardizedFileURL.path
    }

    private static func claudeAgentControlSkillLinkPath(homeDir: String) -> String {
        URL(fileURLWithPath: homeDir)
            .appendingPathComponent(".claude/skills", isDirectory: true)
            .appendingPathComponent(agentControlSkillName, isDirectory: true)
            .standardizedFileURL.path
    }

    /// Legacy duplicate directories that already read `~/.agents/skills` natively.
    /// Cleaned up automatically when they contain an Adeck-managed copy so
    /// agents never display duplicate `adeck-control` entries.
    private static func legacyDuplicateSkillDirs(
        homeDir: String,
        codexHomeDir: String? = nil
    ) -> [String] {
        let roots = [
            URL(fileURLWithPath: codexHomeDir ?? codexHome())
                .appendingPathComponent("skills", isDirectory: true),
            URL(fileURLWithPath: homeDir).appendingPathComponent(".cursor/skills", isDirectory: true),
            URL(fileURLWithPath: homeDir).appendingPathComponent(".gemini/config/skills", isDirectory: true),
            URL(fileURLWithPath: homeDir).appendingPathComponent(".config/opencode/skills", isDirectory: true),
        ]
        return roots.map {
            $0.appendingPathComponent(agentControlSkillName, isDirectory: true).standardizedFileURL.path
        }
    }

    /// Installs or updates the single canonical Adeck-managed `adeck-control`
    /// skill under `~/.adeck/skills/adeck-control/SKILL.md` and exposes it
    /// via symlinks at `~/.agents/skills/adeck-control` (read natively by Codex,
    /// Cursor, OpenCode, Gemini, and Antigravity) and `~/.claude/skills/adeck-control`
    /// (when `~/.claude` exists).
    ///
    /// Release builds always update the shared canonical skill to their own
    /// bundled copy. Debug builds seed it when absent and update an existing
    /// Adeck-managed copy whenever the Debug skill version is >= the installed
    /// version (so local development immediately picks up skill updates while
    /// an older Debug build never downgrades a newer Release skill).
    /// Never overwrites user-maintained skill copies lacking the managed marker.
    static func installAgentControlSkill(
        homeDir: String = NSHomeDirectory(),
        codexHomeDir: String? = nil,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        fm: FileManager = .default
    ) {
        let content = agentControlSkillContent
        guard !content.isEmpty else { return }

        let isDebug = SocketPath.isDebugBundleIdentifier(bundleIdentifier)
        let canonicalDir = canonicalAgentControlSkillDir(homeDir: homeDir)
        let canonicalFile = (canonicalDir as NSString).appendingPathComponent("SKILL.md")
        let contentData = Data(content.utf8)

        var canLinkCanonical = true
        if let existing = try? String(contentsOfFile: canonicalFile, encoding: .utf8) {
            if !existing.contains(agentControlSkillMarker) {
                canLinkCanonical = false
            } else if existing != content {
                let shouldUpdate: Bool
                if !isDebug {
                    shouldUpdate = true
                } else {
                    shouldUpdate = agentControlSkillVersion(in: content) >= agentControlSkillVersion(in: existing)
                }
                if shouldUpdate {
                    try? contentData.write(to: URL(fileURLWithPath: canonicalFile), options: .atomic)
                }
            }
        } else {
            try? fm.createDirectory(atPath: canonicalDir, withIntermediateDirectories: true)
            try? contentData.write(to: URL(fileURLWithPath: canonicalFile), options: .atomic)
        }

        guard canLinkCanonical else { return }

        // Always expose via ~/.agents/skills/adeck-control symlink.
        let globalLink = globalAgentsSkillLinkPath(homeDir: homeDir)
        ensureManagedSkillSymlink(at: globalLink, destination: canonicalDir, fm: fm)

        // Claude Code scans ~/.claude/skills rather than ~/.agents/skills.
        let claudeHome = (homeDir as NSString).appendingPathComponent(".claude")
        var isClaudeDir: ObjCBool = false
        if fm.fileExists(atPath: claudeHome, isDirectory: &isClaudeDir),
           isClaudeDir.boolValue {
            let claudeLink = claudeAgentControlSkillLinkPath(homeDir: homeDir)
            ensureManagedSkillSymlink(at: claudeLink, destination: canonicalDir, fm: fm)
        }

        // Remove any legacy Adeck-managed duplicates from agent directories that
        // already scan ~/.agents/skills natively.
        if !isDebug {
            for legacyDir in legacyDuplicateSkillDirs(homeDir: homeDir, codexHomeDir: codexHomeDir) {
                removeManagedSkillDirectoryIfOurs(at: legacyDir, fm: fm)
            }
        }
    }

    /// Removes Adeck-managed `adeck-control` skill symlinks and canonical
    /// storage. Debug uninstall leaves the shared Release-owned skill intact.
    static func uninstallAgentControlSkill(
        homeDir: String = NSHomeDirectory(),
        codexHomeDir: String? = nil,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        fm: FileManager = .default
    ) {
        guard !SocketPath.isDebugBundleIdentifier(bundleIdentifier) else { return }

        let canonicalDir = canonicalAgentControlSkillDir(homeDir: homeDir)
        let globalLink = globalAgentsSkillLinkPath(homeDir: homeDir)
        let claudeLink = claudeAgentControlSkillLinkPath(homeDir: homeDir)

        removeManagedSkillLinkOrDirectory(at: claudeLink, expectedTargets: [canonicalDir, globalLink], fm: fm)
        removeManagedSkillLinkOrDirectory(at: globalLink, expectedTargets: [canonicalDir], fm: fm)

        for legacyDir in legacyDuplicateSkillDirs(homeDir: homeDir, codexHomeDir: codexHomeDir) {
            removeManagedSkillDirectoryIfOurs(at: legacyDir, fm: fm)
        }

        removeManagedSkillDirectoryIfOurs(at: canonicalDir, fm: fm)
    }

    private static func ensureManagedSkillSymlink(
        at linkPath: String,
        destination: String,
        fm: FileManager
    ) {
        let parentDir = (linkPath as NSString).deletingLastPathComponent
        try? fm.createDirectory(atPath: parentDir, withIntermediateDirectories: true)

        if let currentDest = try? fm.destinationOfSymbolicLink(atPath: linkPath) {
            let normalizedCurrent = URL(fileURLWithPath: currentDest, relativeTo: URL(fileURLWithPath: parentDir))
                .standardizedFileURL.path
            guard normalizedCurrent != destination else { return }
            // Only retarget symlinks pointing into our own managed directories.
            let isOurs = currentDest == destination
                || currentDest.contains("/.adeck/skills/\(agentControlSkillName)")
                || currentDest.contains("/.agents/skills/\(agentControlSkillName)")
            guard isOurs else { return }
            try? fm.removeItem(atPath: linkPath)
            try? fm.createSymbolicLink(atPath: linkPath, withDestinationPath: destination)
            return
        }

        if fm.fileExists(atPath: linkPath) {
            // Migrate a previous Adeck-managed real directory to a symlink,
            // while preserving any user-maintained copy lacking the marker.
            let existingFile = (linkPath as NSString).appendingPathComponent("SKILL.md")
            guard let existing = try? String(contentsOfFile: existingFile, encoding: .utf8),
                  existing.contains(agentControlSkillMarker) else {
                return
            }
            try? fm.removeItem(atPath: linkPath)
        }

        try? fm.createSymbolicLink(atPath: linkPath, withDestinationPath: destination)
    }

    private static func removeManagedSkillLinkOrDirectory(
        at path: String,
        expectedTargets: [String],
        fm: FileManager
    ) {
        if let destination = try? fm.destinationOfSymbolicLink(atPath: path) {
            let parentDir = (path as NSString).deletingLastPathComponent
            let normalized = URL(fileURLWithPath: destination, relativeTo: URL(fileURLWithPath: parentDir))
                .standardizedFileURL.path
            if expectedTargets.contains(normalized) || expectedTargets.contains(destination) {
                try? fm.removeItem(atPath: path)
            }
            return
        }
        removeManagedSkillDirectoryIfOurs(at: path, fm: fm)
    }

    private static func removeManagedSkillDirectoryIfOurs(at skillDir: String, fm: FileManager) {
        let skillFile = (skillDir as NSString).appendingPathComponent("SKILL.md")
        guard let existing = try? String(contentsOfFile: skillFile, encoding: .utf8),
              existing.contains(agentControlSkillMarker) else {
            return
        }
        try? fm.removeItem(atPath: skillFile)
        if let contents = try? fm.contentsOfDirectory(atPath: skillDir), contents.isEmpty {
            try? fm.removeItem(atPath: skillDir)
        }
    }

    // MARK: - Hook Diagnostics & Policy Conflict Detection

    /// Inspects Claude's `settings.json` for policy flags or syntax errors that
    /// silently suppress hook execution.
    static func inspectClaudePolicyWarnings(
        settingsPath: String = NSHomeDirectory() + "/.claude/settings.json",
        fileManager: FileManager = .default
    ) -> [HookDiagnosticWarning] {
        guard fileManager.fileExists(atPath: settingsPath) else { return [] }
        guard let root = parseJSONFile(at: settingsPath, fm: fileManager) else {
            return [HookDiagnosticWarning(
                code: "config_unparseable_json",
                severity: .error,
                message: "Claude settings.json is not valid JSON; Adeck cannot install or update hooks until syntax errors are fixed."
            )]
        }
        var warnings: [HookDiagnosticWarning] = []
        if root["disableAllHooks"] as? Bool == true {
            warnings.append(HookDiagnosticWarning(
                code: "claude_hooks_disabled",
                severity: .error,
                message: "Claude settings.json sets `disableAllHooks: true`, which prevents all Adeck status hooks from firing."
            ))
        }
        if root["allowManagedHooksOnly"] as? Bool == true {
            warnings.append(HookDiagnosticWarning(
                code: "claude_managed_hooks_only",
                severity: .warning,
                message: "Claude settings.json sets `allowManagedHooksOnly: true`, which blocks user-level hooks unless allowed by managed policy."
            ))
        }
        return warnings
    }

    /// Inspects Codex's `config.toml` for disabled hooks feature flags.
    static func inspectCodexPolicyWarnings(
        codexHomeDir: String = codexHome(),
        fileManager: FileManager = .default
    ) -> [HookDiagnosticWarning] {
        let configPath = (codexHomeDir as NSString).appendingPathComponent("config.toml")
        guard fileManager.fileExists(atPath: configPath),
              let data = fileManager.contents(atPath: configPath),
              let contents = String(data: data, encoding: .utf8) else {
            return []
        }
        let hooksFalsePattern = #"(?m)^\s*hooks\s*=\s*false\s*(#.*)?$"#
        if contents.range(of: hooksFalsePattern, options: .regularExpression) != nil {
            return [HookDiagnosticWarning(
                code: "codex_hooks_disabled",
                severity: .error,
                message: "Codex config.toml sets `hooks = false`, which disables all Codex lifecycle hooks. Run `adeck +ctl hooks repair` to enable."
            )]
        }
        return []
    }

    /// Inspects hook installation status, detected binaries/versions, and policy
    /// conflicts across all built-in and custom Agent CLIs.
    static func inspectHookDiagnostics(
        recentHookEvents: [AppState.DiagnosticHookEvent] = [],
        homeDirectory: String = NSHomeDirectory(),
        fileManager: FileManager = .default,
        socketPath: String = HookServer.socketPath,
        socketProbe: (String) -> Bool = { HookServer.canConnect(to: $0) }
    ) -> HookDiagnosticReport {
        let binDirs = defaultBinarySearchDirectories(homeDirectory: homeDirectory, fileManager: fileManager)
        let appDirs = defaultApplicationDirectories(homeDirectory: homeDirectory)
        let bridgePath = SocketPath.bridgeBinaryPath(homeDirectory: homeDirectory)
        let bridgeReady = fileManager.isExecutableFile(atPath: bridgePath)
        let socketListening = socketProbe(socketPath)

        var globalWarnings: [HookDiagnosticWarning] = []
        if !bridgeReady {
            globalWarnings.append(HookDiagnosticWarning(
                code: "bridge_binary_missing",
                severity: .error,
                message: "Hook bridge binary missing or not executable at \(bridgePath). Run `adeck +ctl hooks repair`."
            ))
        }
        if !socketListening {
            globalWarnings.append(HookDiagnosticWarning(
                code: "hook_socket_inactive",
                severity: .warning,
                message: "HookServer socket is not active at \(socketPath)."
            ))
        }

        // Index last received hook timestamp and event count by normalized source.
        var lastEventBySource: [String: Date] = [:]
        var eventCountBySource: [String: Int] = [:]
        for item in recentHookEvents {
            let normalized = SessionSnapshot.normalizedSupportedSource(item.source)
                ?? item.source?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                ?? ""
            guard !normalized.isEmpty else { continue }
            eventCountBySource[normalized, default: 0] += 1
            if let existing = lastEventBySource[normalized] {
                if item.timestamp > existing { lastEventBySource[normalized] = item.timestamp }
            } else {
                lastEventBySource[normalized] = item.timestamp
            }
        }

        var entries: [(source: String, name: String, configPath: String, hookMode: String, cli: CLIConfig?)] = allCLIs
            .filter { $0.format != .cline }
            .map { cli in
                let mode: String
                switch cli.source {
                case "pi", "omp": mode = "extension"
                case "amp": mode = "plugin"
                default: mode = "hooks"
                }
                return (cli.source, cli.name, cli.displayConfigPath, mode, cli)
            }
        if !entries.contains(where: { $0.source == "opencode" }) {
            let insertIndex = min(3, entries.count)
            entries.insert(
                ("opencode", "OpenCode", "~/.config/opencode/plugins/adeck.js", "plugin", nil),
                at: insertIndex
            )
        }
        if !entries.contains(where: { $0.source == "aider" }) {
            entries.append(("aider", "Aider", "", "process_only", nil))
        }
        if !entries.contains(where: { $0.source == "cline" }) {
            entries.append(("cline", "Cline", "", "manual", nil))
        }

        let claudeVersion = detectClaudeVersion(searchDirectories: binDirs, fileManager: fileManager)

        let cliDiagnostics: [HookCLIDiagnostic] = entries.map { entry in
            let installed = detectCLIInstalled(
                source: entry.source,
                searchDirectories: binDirs,
                applicationDirectories: appDirs,
                homeDirectory: homeDirectory,
                fileManager: fileManager
            )
            let binPath = detectedBinaryPath(
                for: entry.source,
                searchDirectories: binDirs,
                homeDirectory: homeDirectory,
                fileManager: fileManager
            )
            let enabled = (entry.hookMode == "process_only" || entry.hookMode == "manual")
                ? installed
                : shouldManageCLI(source: entry.source, isInstalled: { _ in installed })
            let hookInstalled = (entry.hookMode == "process_only" || entry.hookMode == "manual")
                ? false
                : isInstalled(source: entry.source)

            var warnings: [HookDiagnosticWarning] = []
            if entry.source == "claude" {
                warnings.append(contentsOf: inspectClaudePolicyWarnings(
                    settingsPath: (homeDirectory as NSString).appendingPathComponent(".claude/settings.json"),
                    fileManager: fileManager
                ))
            } else if entry.source == "codex" {
                warnings.append(contentsOf: inspectCodexPolicyWarnings(
                    codexHomeDir: codexHome(),
                    fileManager: fileManager
                ))
            } else if let cli = entry.cli,
                      cli.format != .kimi && cli.format != .traecli && cli.format != .hermes && cli.format != .none,
                      fileManager.fileExists(atPath: cli.fullPath),
                      parseJSONFile(at: cli.fullPath, fm: fileManager) == nil {
                warnings.append(HookDiagnosticWarning(
                    code: "config_unparseable_json",
                    severity: .error,
                    message: "Config file \(cli.displayConfigPath) is not valid JSON; Adeck skipped modifying it."
                ))
            }

            if installed && enabled && entry.hookMode != "process_only" && entry.hookMode != "manual" && !hookInstalled {
                warnings.append(HookDiagnosticWarning(
                    code: "hooks_not_installed",
                    severity: .warning,
                    message: "\(entry.name) is installed on this Mac, but Adeck hooks are missing or outdated. Run `adeck +ctl hooks repair`."
                ))
            }
            if entry.source == "kiro" && hookInstalled {
                warnings.append(HookDiagnosticWarning(
                    code: "kiro_agent_flag_required",
                    severity: .info,
                    message: "Launch Kiro with `kiro --agent adeck` (or `kiro-cli chat --agent adeck`) to activate Adeck hooks."
                ))
            }

            let lookupKey = SessionSnapshot.normalizedSupportedSource(entry.source) ?? entry.source
            return HookCLIDiagnostic(
                source: entry.source,
                name: entry.name,
                hookMode: entry.hookMode,
                configPath: entry.configPath,
                installedOnMachine: installed,
                detectedBinaryPath: binPath,
                detectedVersion: entry.source == "claude" ? claudeVersion : nil,
                enabled: enabled,
                hookInstalled: hookInstalled,
                lastHookReceivedAt: lastEventBySource[lookupKey],
                recentEventCount: eventCountBySource[lookupKey] ?? 0,
                warnings: warnings
            )
        }

        let sorted = cliDiagnostics.filter(\.installedOnMachine) + cliDiagnostics.filter { !$0.installedOnMachine }
        return HookDiagnosticReport(
            hooksEnabled: AgentHooksSettings.isEnabled(),
            socketPath: socketPath,
            socketListening: socketListening,
            bridgePath: bridgePath,
            bridgeReady: bridgeReady,
            warnings: globalWarnings,
            clis: sorted
        )
    }
}

public struct HookDiagnosticWarning: Equatable, Sendable, Codable {
    public enum Severity: String, Equatable, Sendable, Codable {
        case info
        case warning
        case error
    }

    public let code: String
    public let severity: Severity
    public let message: String

    public init(code: String, severity: Severity, message: String) {
        self.code = code
        self.severity = severity
        self.message = message
    }
}

public struct HookCLIDiagnostic: Identifiable, Equatable, Sendable {
    public var id: String { source }
    public let source: String
    public let name: String
    public let hookMode: String
    public let configPath: String
    public let installedOnMachine: Bool
    public let detectedBinaryPath: String?
    public let detectedVersion: String?
    public let enabled: Bool
    public let hookInstalled: Bool
    public let lastHookReceivedAt: Date?
    public let recentEventCount: Int
    public let warnings: [HookDiagnosticWarning]
}

public struct HookDiagnosticReport: Equatable, Sendable {
    public let hooksEnabled: Bool
    public let socketPath: String
    public let socketListening: Bool
    public let bridgePath: String
    public let bridgeReady: Bool
    public let warnings: [HookDiagnosticWarning]
    public let clis: [HookCLIDiagnostic]
}
