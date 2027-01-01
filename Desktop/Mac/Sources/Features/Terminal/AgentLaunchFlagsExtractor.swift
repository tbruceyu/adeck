import Foundation

/// Extracts safe, repeatable launch flags and agent identity from a live
/// foreground process group (`KERN_PROCARGS2`) so restored terminal and
/// AdeckDaemon sessions preserve permission modes, models, and wrapper binaries
/// without leaking secrets or re-sending one-shot prompts.
///
/// Protocol-level agent identification, per-CLI flag whitelists, resume
/// directives, secret filtering, permission-mode flag mapping, and argument
/// deduplication live in the shared Rust `adeck-agent-core` crate.
enum AgentLaunchFlagsExtractor {
    struct ExtractedAgentInvocation: Equatable, Sendable {
        let agentID: String
        let executableOverride: String?
        let sessionIDFromArgv: String?
        let resumesLatestSession: Bool
        let safeArguments: [String]
        let permissionMode: String?

        init(
            agentID: String,
            executableOverride: String?,
            sessionIDFromArgv: String?,
            resumesLatestSession: Bool = false,
            safeArguments: [String],
            permissionMode: String?
        ) {
            self.agentID = agentID
            self.executableOverride = executableOverride
            self.sessionIDFromArgv = sessionIDFromArgv
            self.resumesLatestSession = resumesLatestSession
            self.safeArguments = safeArguments
            self.permissionMode = permissionMode
        }

        fileprivate init(_ raw: AdeckDaemonAgentClient.RawExtractedAgentInvocation) {
            self.agentID = raw.agentId
            self.executableOverride = raw.executableOverride
            self.sessionIDFromArgv = raw.sessionIdFromArgv
            self.resumesLatestSession = raw.resumesLatestSession
            self.safeArguments = raw.safeArguments
            self.permissionMode = raw.permissionMode
        }
    }

    /// Inspect processes in a terminal's foreground process group and return the
    /// active resumable coding agent invocation, if any.
    static func extract(from processes: [Ghostty.Surface.ProcessIdentity]) -> ExtractedAgentInvocation? {
        // Iterate newest/deepest PIDs first so child CLIs take precedence over wrapper shells.
        for process in processes.reversed() {
            if let extracted = extract(
                executablePath: process.executablePath,
                arguments: process.arguments
            ) {
                return extracted
            }
        }
        return nil
    }

    /// Fallback extractor for shell command history strings (for example
    /// `FOO=1 agy --dangerously-skip-permissions`) when the live foreground
    /// process group did not expose the agent binary at save time.
    static func extract(fromShellCommand command: String) -> ExtractedAgentInvocation? {
        AdeckDaemonAgentClient.extractLaunchFlagsSync(fromShellCommand: command)
            .map(ExtractedAgentInvocation.init)
    }

    /// Inspect a single process's executable path and argv.
    static func extract(
        executablePath: String?,
        arguments: [String]
    ) -> ExtractedAgentInvocation? {
        AdeckDaemonAgentClient.extractLaunchFlagsSync(
            executablePath: executablePath,
            arguments: arguments
        ).map(ExtractedAgentInvocation.init)
    }

    /// Resolve the effective permission mode at save time, prioritizing live
    /// runtime state (CLI hook `permissionMode`, Cursor YOLO, or explicit
    /// viewport status banner) over stale startup argv flags so mid-session
    /// mode switches (such as `Shift+Tab`) survive restarts.
    static func resolveLivePermissionMode(
        hookPermissionMode: String?,
        hookIsYoloMode: Bool?,
        liveViewport: String?,
        argvPermissionMode: String?
    ) -> (permissionMode: String?, isLiveOverride: Bool) {
        if let rawPerm = hookPermissionMode,
           let parsed = AgentLivePermissionMode(rawModeValue: rawPerm) {
            return (parsed.rawValue, true)
        }
        if hookIsYoloMode == true {
            return (AgentLivePermissionMode.fullAccess.rawValue, true)
        }
        if let viewport = liveViewport, !viewport.isEmpty,
           let explicitViewportMode = AgentLivePermissionMode.detectFromViewport(viewport, explicitOnly: true) {
            return (explicitViewportMode.rawValue, true)
        }
        if let argvPermissionMode,
           let parsed = AgentLivePermissionMode(rawModeValue: argvPermissionMode) {
            return (parsed.rawValue, false)
        }
        if let viewport = liveViewport, !viewport.isEmpty,
           let fallbackMode = AgentLivePermissionMode.detectFromViewport(viewport, explicitOnly: false) {
            return (fallbackMode.rawValue, false)
        }
        return (nil, false)
    }

    /// Supplement extracted argv flags with a runtime permission mode (for example
    /// if the user toggled Shift+Tab to `plan` or `acceptEdits` mid-session).
    static func mergingPermissionMode(
        _ rawPermissionMode: String?,
        forAgentID agentID: String,
        into arguments: [String],
        overrideExisting: Bool = false
    ) -> [String] {
        AdeckDaemonAgentClient.mergePermissionModeSync(
            rawPermissionMode,
            agentID: agentID,
            arguments: arguments,
            overrideExisting: overrideExisting
        )
    }

    /// Deduplicates extracted or persisted launch arguments via AdeckDaemon TCP/IP API.
    static func deduplicateArguments(_ args: [String]) -> [String] {
        AdeckDaemonAgentClient.deduplicateArgumentsSync(args)
    }
}
