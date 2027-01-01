import Foundation

public struct RemoteHost: Identifiable, Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var host: String
    public var user: String
    public var port: Int?
    public var identityFile: String
    public var autoConnect: Bool
    /// Optional SSH_AUTH_SOCK path — lets password-manager-backed SSH agents
    /// (1Password, Bitwarden, etc.) sign the handshake when the GUI launch
    /// didn't inherit the env var from a shell. See issue #81.
    public var authSocket: String
    /// Canonical SSH host key (e.g. `user@hostname` or `user@hostname:port`)
    /// recorded when hooks are injected from an active Adeck SSH tab so host
    /// matching succeeds whether referenced by SSH config alias or hostKey.
    public var hostKey: String

    public init(
        id: String = UUID().uuidString,
        name: String,
        host: String,
        user: String = "",
        port: Int? = nil,
        identityFile: String = "",
        autoConnect: Bool = false,
        authSocket: String = "",
        hostKey: String = ""
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.user = user
        self.port = port
        self.identityFile = identityFile
        self.autoConnect = autoConnect
        self.authSocket = authSocket
        self.hostKey = hostKey
    }

    // Backward compatibility: hosts persisted before authSocket/hostKey existed decode with ""
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.host = try c.decode(String.self, forKey: .host)
        self.user = try c.decode(String.self, forKey: .user)
        self.port = try c.decodeIfPresent(Int.self, forKey: .port)
        self.identityFile = try c.decode(String.self, forKey: .identityFile)
        self.autoConnect = try c.decode(Bool.self, forKey: .autoConnect)
        self.authSocket = try c.decodeIfPresent(String.self, forKey: .authSocket) ?? ""
        self.hostKey = try c.decodeIfPresent(String.self, forKey: .hostKey) ?? ""
    }

    public var sshTarget: String {
        let trimmedUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedUser.isEmpty {
            return host.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return "\(trimmedUser)@\(host.trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    /// Legacy shared fallback socket path. The live per-user path is resolved at
    /// connect time via `RemoteInstaller.prepareRemoteSocketPath` (#193); this value
    /// is only used when probing the remote UID fails.
    public var remoteSocketPath: String { "/tmp/adeck-hook.sock" }

    public var displayAddress: String {
        if let port {
            return "\(sshTarget):\(port)"
        }
        return sshTarget
    }
}
