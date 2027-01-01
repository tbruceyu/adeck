import Foundation

/// Endpoint metadata from a local SSH client's argv, without resolving config or contacting the host.
/// Backed by the cross-platform Rust implementation in `Desktop/AdeckDeskCore` (`ssh_identity.rs`).
struct SSHConnectionIdentity: Equatable, Decodable, Sendable {
    let host: String
    let user: String?
    let port: Int?

    var groupLabel: String {
        let hostname = host.contains(":") ? "[\(host)]" : host
        return (user.map { "\($0)@" } ?? "") + hostname + (port.map { ":\($0)" } ?? "")
    }

    static func parse(arguments: [String]) -> Self? {
        guard let json = DeskCoreFFIJSON.encode(arguments),
              let raw = DeskCoreFFIJSON.takeString(json.withCString { adeck_desk_ssh_identity_parse_json($0) }) else {
            return nil
        }
        return DeskCoreFFIJSON.decode(Self.self, from: raw)
    }

    /// Extracts the underlying SSH destination from a Ghostty/Adeck `+ssh` wrapper's argv.
    static func parseWrapper(arguments: [String]) -> Self? {
        guard let json = DeskCoreFFIJSON.encode(arguments),
              let raw = DeskCoreFFIJSON.takeString(json.withCString { adeck_desk_ssh_identity_parse_wrapper_json($0) }) else {
            return nil
        }
        return DeskCoreFFIJSON.decode(Self.self, from: raw)
    }

    /// Recognizes non-interactive transport commands invoked over SSH by local tools
    /// such as `git fetch`/`push`/`clone`, `scp`, `rsync`, `sftp`, `hg`, `svn`, or `borg`.
    /// Those ephemeral helper connections must not classify a local shell tab as a remote SSH host.
    static func isNonInteractiveTransportInvocation(arguments: [String]) -> Bool {
        guard let json = DeskCoreFFIJSON.encode(arguments) else { return false }
        return json.withCString { adeck_desk_ssh_is_non_interactive_transport($0) }
    }
}

enum SSHConnectionState: Equatable, Sendable {
    case unknown
    case local
    case remote(SSHConnectionIdentity)
}

/// Includes negative results so normal rail redraws do not enumerate foreground processes.
struct SSHConnectionCache {
    private var groupID: Int?
    private var checkedAt: TimeInterval = -.infinity
    private var value: SSHConnectionState = .unknown

    mutating func state(groupID: Int?, now: TimeInterval, load: (Int) -> SSHConnectionState) -> SSHConnectionState {
        guard let groupID else {
            self.groupID = nil
            checkedAt = -.infinity
            value = .unknown
            return value
        }
        if self.groupID == groupID, value != .unknown, now - checkedAt < 2 { return value }
        self.groupID = groupID
        checkedAt = now
        value = load(groupID)
        return value
    }

    mutating func invalidate() {
        checkedAt = -.infinity
    }
}

/// Extracts the most recent remote shell working directory from visible terminal lines
/// when a remote SSH host prints its prompt without emitting OSC 0/2 window title updates.
/// Backed by Rust `Desktop/AdeckDeskCore`.
enum RemotePromptDirectoryParser {
    static func parse(
        visibleText: String,
        endpoint: SSHConnectionIdentity,
        localHostnames: Set<String>
    ) -> String? {
        guard let localsJSON = DeskCoreFFIJSON.encode(Array(localHostnames)) else { return nil }
        return DeskCoreFFIJSON.takeString(
            visibleText.withCString { textPtr in
                endpoint.host.withCString { hostPtr in
                    localsJSON.withCString { localsPtr in
                        adeck_desk_ssh_parse_prompt_directory(textPtr, hostPtr, localsPtr)
                    }
                }
            }
        )
    }
}

/// Caches the most recent remote directory observed for an SSH endpoint so
/// fullscreen TUIs or scrolled command output keep the tab in its last directory.
struct RemotePromptDirectoryCache: Equatable, Sendable {
    private var endpoint: SSHConnectionIdentity?
    private var directory: String?
    private var checkedAt: TimeInterval = -.infinity

    mutating func reset() {
        endpoint = nil
        directory = nil
        checkedAt = -.infinity
    }

    mutating func record(directory: String, for endpoint: SSHConnectionIdentity, now: TimeInterval) {
        self.endpoint = endpoint
        self.directory = directory
        checkedAt = now
    }

    mutating func directory(
        for endpoint: SSHConnectionIdentity,
        now: TimeInterval,
        ttl: TimeInterval = 0.45,
        load: () -> String?
    ) -> String? {
        if self.endpoint != endpoint {
            self.endpoint = endpoint
            directory = nil
            checkedAt = -.infinity
        }
        if now - checkedAt < ttl { return directory }
        checkedAt = now
        if let parsed = load() {
            directory = parsed
        }
        return directory
    }
}

/// Builds cloned SSH commands that preserve the source session's terminal
/// environment (such as `TERM`) and optionally start in the remote directory.
/// Backed by Rust `Desktop/AdeckDeskCore`.
enum SSHCloneCommandBuilder {
    struct ParsedInvocation: Equatable, Decodable {
        let destinationIndex: Int
        let hasForceTTY: Bool
        let hasDisableTTY: Bool
        let hasExplicitRemoteCommandOption: Bool
        let trailingArguments: [String]

        enum CodingKeys: String, CodingKey {
            case destinationIndex = "destination_index"
            case hasForceTTY = "has_force_tty"
            case hasDisableTTY = "has_disable_tty"
            case hasExplicitRemoteCommandOption = "has_explicit_remote_command_option"
            case trailingArguments = "trailing_arguments"
        }
    }

    static func parseInvocation(sshArguments: [String]) -> ParsedInvocation? {
        guard let json = DeskCoreFFIJSON.encode(sshArguments),
              let raw = DeskCoreFFIJSON.takeString(json.withCString { adeck_desk_ssh_parse_invocation_json($0) }) else {
            return nil
        }
        return DeskCoreFFIJSON.decode(ParsedInvocation.self, from: raw)
    }

    static func isGeneratedRemoteCdCommand(_ command: String) -> Bool {
        command.withCString { adeck_desk_ssh_is_generated_remote_cd($0) }
    }

    static func remoteCdCommand(for remoteDirectory: String?) -> String? {
        let ptr: UnsafeMutablePointer<CChar>?
        if let remoteDirectory {
            ptr = remoteDirectory.withCString { adeck_desk_ssh_remote_cd_command($0) }
        } else {
            ptr = adeck_desk_ssh_remote_cd_command(nil)
        }
        return DeskCoreFFIJSON.takeString(ptr)
    }

    /// Rewrites an interactive SSH argument list to land in `remoteDirectory`
    /// while preserving user-supplied remote commands and non-TTY invocations.
    static func applyRemoteDirectory(
        _ remoteDirectory: String?,
        to sshArguments: [String]
    ) -> [String]? {
        guard let argsJSON = DeskCoreFFIJSON.encode(sshArguments) else { return nil }
        let ptr: UnsafeMutablePointer<CChar>? = argsJSON.withCString { argsPtr in
            if let remoteDirectory {
                return remoteDirectory.withCString { dirPtr in
                    adeck_desk_ssh_apply_remote_directory_json(dirPtr, argsPtr)
                }
            }
            return adeck_desk_ssh_apply_remote_directory_json(nil, argsPtr)
        }
        guard let raw = DeskCoreFFIJSON.takeString(ptr) else { return nil }
        return DeskCoreFFIJSON.decode([String].self, from: raw)
    }

    struct ParsedWrapperInvocation: Equatable, Decodable {
        let wrapperFlags: [String]
        let hasSeparator: Bool
        let sshArguments: [String]

        enum CodingKeys: String, CodingKey {
            case wrapperFlags = "wrapper_flags"
            case hasSeparator = "has_separator"
            case sshArguments = "ssh_arguments"
        }
    }

    static func parseWrapperInvocation(arguments: [String]) -> ParsedWrapperInvocation? {
        guard let json = DeskCoreFFIJSON.encode(arguments),
              let raw = DeskCoreFFIJSON.takeString(json.withCString { adeck_desk_ssh_parse_wrapper_invocation_json($0) }) else {
            return nil
        }
        return DeskCoreFFIJSON.decode(ParsedWrapperInvocation.self, from: raw)
    }

    /// Translates `ssh-env` / `ssh-terminfo` features into `+ssh` wrapper flags,
    /// matching the shell-integration `ssh()` function exactly.
    static func wrapperFlags(sshEnv: Bool, sshTerminfo: Bool) -> [String] {
        guard let raw = DeskCoreFFIJSON.takeString(adeck_desk_ssh_wrapper_flags_json(sshEnv, sshTerminfo)) else {
            return []
        }
        return DeskCoreFFIJSON.decode([String].self, from: raw) ?? []
    }

    /// Parses `ssh-env` and `ssh-terminfo` flags from `GHOSTTY_SHELL_FEATURES`,
    /// or returns `nil` when the variable is absent or empty.
    static func shellIntegrationSSHFlags(
        from environment: [String: String]
    ) -> (sshEnv: Bool, sshTerminfo: Bool)? {
        guard let rawFeatures = environment["GHOSTTY_SHELL_FEATURES"],
              !rawFeatures.isEmpty else { return nil }
        let features = Set(rawFeatures.split(separator: ",").map(String.init))
        return (
            sshEnv: features.contains("ssh-env"),
            sshTerminfo: features.contains("ssh-terminfo")
        )
    }

    /// Removes the `-o SendEnv=...` flags injected by `ghostty +ssh` before the
    /// destination host so re-wrapping a direct `ssh` command with `+ssh` does
    /// not duplicate them. User `-o` options and remote arguments are preserved.
    static func strippingGhosttyForwardedEnvOptions(from sshArguments: [String]) -> [String] {
        guard let json = DeskCoreFFIJSON.encode(sshArguments),
              let raw = DeskCoreFFIJSON.takeString(json.withCString { adeck_desk_ssh_strip_ghostty_env_json($0) }) else {
            return sshArguments
        }
        return DeskCoreFFIJSON.decode([String].self, from: raw) ?? sshArguments
    }

    /// Returns true when a `+ssh` wrapper invocation matches Ghostty's shell
    /// integration `ssh` function for `GHOSTTY_SHELL_FEATURES`, meaning a
    /// plain `ssh ...` in the new shell will apply the same `TERM`, `SendEnv`,
    /// and terminfo configuration.
    static func matchesShellIntegration(
        _ wrapper: ParsedWrapperInvocation,
        environment: [String: String]
    ) -> Bool {
        guard wrapper.hasSeparator,
              let flags = shellIntegrationSSHFlags(from: environment),
              flags.sshEnv || flags.sshTerminfo else { return false }

        let expectedFlags = wrapperFlags(sshEnv: flags.sshEnv, sshTerminfo: flags.sshTerminfo)
        return wrapper.wrapperFlags.count == expectedFlags.count
            && Set(wrapper.wrapperFlags) == Set(expectedFlags)
    }

    /// Builds `/usr/bin/env KEY=VALUE ...` prefix tokens to preserve the source
    /// SSH process's terminal environment (`TERM` always when present, plus any
    /// forwarded terminal/locale vars that differ from an explicit baseline).
    static func environmentPrefixTokens(
        from terminalEnvironment: [String: String],
        inheritedEnvironment: [String: String]
    ) -> [String] {
        guard let termJSON = DeskCoreFFIJSON.encode(terminalEnvironment),
              let inhJSON = DeskCoreFFIJSON.encode(inheritedEnvironment),
              let raw = DeskCoreFFIJSON.takeString(
                termJSON.withCString { tPtr in
                    inhJSON.withCString { iPtr in
                        adeck_desk_ssh_env_prefix_tokens_json(tPtr, iPtr)
                    }
                }
              ) else {
            return []
        }
        return DeskCoreFFIJSON.decode([String].self, from: raw) ?? []
    }
}

/// Shared internal helpers for marshaling JSON and owned C buffers across the
/// `Desktop/AdeckDeskCore` C99 ABI boundary.
enum DeskCoreFFIJSON {
    static func takeString(_ ptr: UnsafeMutablePointer<CChar>?) -> String? {
        guard let ptr else { return nil }
        defer { adeck_desk_string_free(ptr) }
        return String(cString: ptr)
    }

    static func takeBytes(_ ptr: UnsafeMutablePointer<UInt8>?, count: Int) -> Data {
        guard let ptr, count > 0 else { return Data() }
        defer { adeck_desk_bytes_free(ptr, count) }
        return Data(bytes: ptr, count: count)
    }

    static func encode<T: Encodable>(_ value: T) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decode<T: Decodable>(_ type: T.Type, from json: String) -> T? {
        guard let data = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
