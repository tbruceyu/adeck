#if os(macOS)
import Foundation
import Security

enum RemoteTransport {
    static let session = URLSession(configuration: .default)
}

struct RemoteUser: Codable, Identifiable, Equatable, Sendable {
    let id: String
    let username: String
    let email: String?
    let email_verified: Bool?
    let requires_email_binding: Bool?

    init(
        id: String,
        username: String,
        email: String? = nil,
        email_verified: Bool? = nil,
        requires_email_binding: Bool? = nil
    ) {
        self.id = id
        self.username = username
        self.email = email
        self.email_verified = email_verified
        self.requires_email_binding = requires_email_binding
    }
}
struct RemoteLogin: Codable, Sendable {
    let token: String
    let auth_session_id: String
    let user: RemoteUser
}
struct RemoteIdentity: Codable, Sendable { let user: RemoteUser; let auth_session_id: String }
struct RegisteredRemoteDevice: Codable, Sendable {
    let id: String
    let name: String
    let host_name: String?
    let label: String?
    let e2ee_public_key: String?
    let e2ee_key_fingerprint: String?
}
struct RemoteDevice: Codable, Identifiable, Sendable {
    let id: String
    let name: String
    let host_name: String?
    let label: String?
    let e2ee_public_key: String?
    let e2ee_key_fingerprint: String?
    let online: Bool
    let last_seen: String
    let terminal_count: Int
}
struct RemoteTerminal: Codable, Identifiable, Sendable {
    let id: String
    let name: String
    let ended: Bool
}
struct RemoteLoginDevice: Codable, Identifiable, Sendable {
    let id: String
    let device_name: String
    let platform: String
    let last_seen: String
    let is_current: Bool
}
struct RemoteIdentitiesResponsePayload: Codable, Equatable, Sendable {
    let has_password: Bool
}
struct RemoteUsernameAvailabilityPayload: Codable, Equatable, Sendable {
    let username: String
    let valid: Bool
    let available: Bool
    let is_current: Bool
    let reason: String?
}
struct RemoteUpdateCredentialsPayload: Codable, Equatable, Sendable {
    let user: RemoteUser
    let has_password: Bool
}
struct RemoteServerCapabilitiesPayload: Codable, Equatable, Sendable {
    let mode: String?
    let password_auth: Bool?
    let registration_enabled: Bool?

    init(
        mode: String? = nil,
        password_auth: Bool? = nil,
        registration_enabled: Bool? = nil
    ) {
        self.mode = mode
        self.password_auth = password_auth
        self.registration_enabled = registration_enabled
    }
}
struct RemoteResponse<T: Decodable>: Decodable { let data: T }
struct RemoteAPIError: Error, LocalizedError {
    let code: String
    let status: Int
    var unauthorized: Bool { status == 401 }
    var isTransient: Bool {
        status == 429 || status >= 500 || status == 0 || code == "rate_limited" || code == "network"
    }
    var errorDescription: String? {
        switch code {
        case "invalid_credentials": return String(localized: "Incorrect username or password.")
        case "username_taken": return String(localized: "This username is already taken.")
        case "registration_disabled": return String(localized: "New account registration is disabled on this server.")
        case "invalid_username": return String(localized: "Use 3–64 letters, numbers, dots, dashes or underscores.")
        case "invalid_password": return String(localized: "Use a password with 8–256 characters.")
        case "invalid_current_password": return String(localized: "Current password is incorrect.")
        case "invalid_label": return String(localized: "Use 1–128 characters without line breaks.")
        case "session_revoked", "unauthorized": return String(localized: "This login was revoked. Please log in again.")
        case "account_disabled": return String(localized: "Your account has been disabled.")
        case "device_offline": return String(localized: "This Mac is offline.")
        case "terminal_ended": return String(localized: "This terminal has ended.")
        case "terminal_busy": return String(localized: "This terminal is being controlled by another device.")
        case "operation_unknown": return String(localized: "The operation could not be confirmed. Refresh the terminal list before trying again.")
        case "rate_limited": return String(localized: "Too many requests. Wait a moment and try again.")
        case "host_key_mismatch": return String(localized: "Host encryption key does not match the registered device key.")
        case "host_proof_failed": return String(localized: "Host encryption key verification failed.")
        case "e2ee_required", "plaintext_relay_disabled": return String(localized: "End-to-end encrypted relay is required.")
        case "forbidden", "not_found": return String(localized: "You do not have access to this device or terminal.")
        default: return String(localized: "Unable to connect. Check your connection and try again.")
        }
    }
}

enum RemoteCredentialStore {
    private static let directoryPermissions = 0o700
    private static let filePermissions = 0o600

    private static var directoryURL: URL {
        let fileManager = FileManager.default
        let base = (try? fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )) ?? fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "dev.adeck.mac", isDirectory: true)
            .appendingPathComponent("remote-access", isDirectory: true)
    }

    private static var credentialURL: URL {
        directoryURL.appendingPathComponent("credential.json", isDirectory: false)
    }

    static func read() -> Data? {
        try? Data(contentsOf: credentialURL)
    }

    static func save(_ data: Data?) throws {
        let fileManager = FileManager.default
        let directory = directoryURL
        let credential = credentialURL

        guard let data else {
            do {
                try fileManager.removeItem(at: credential)
            } catch let error as CocoaError where error.code == .fileNoSuchFile {
                return
            }
            return
        }

        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try fileManager.setAttributes(
            [.posixPermissions: directoryPermissions],
            ofItemAtPath: directory.path
        )
        try data.write(to: credential, options: .atomic)
        try fileManager.setAttributes(
            [.posixPermissions: filePermissions],
            ofItemAtPath: credential.path
        )
    }
}

@MainActor
final class RemoteAPI {
    var baseURL: URL
    var token: String?
    init(baseURL: URL, token: String? = nil) { self.baseURL = baseURL; self.token = token }
    static func serverURL(_ value: String) throws -> URL {
        guard let url = URL(string: value.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = url.host, url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.scheme == "http" || url.scheme == "https"
        else { throw RemoteAPIError(code: "invalid_server", status: 0) }
        return url
    }
    func requestURL(for path: String) -> URL {
        let parts = path.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let base = baseURL.appendingPathComponent("api/" + String(parts[0]))
        guard parts.count == 2,
              var components = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            return base
        }
        components.percentEncodedQuery = String(parts[1])
        return components.url ?? base
    }

    func request<T: Decodable & Sendable>(_ path: String, method: String = "GET", body: [String: Any]? = nil) async throws -> T {
        try Task.checkCancellation()
        var request = URLRequest(url: requestURL(for: path))
        request.httpMethod = method
        request.timeoutInterval = 15
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await RemoteTransport.session.data(for: request)
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw RemoteAPIError(code: "network", status: 0) }
        guard (200..<300).contains(http.statusCode) else {
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            let fallbackCode = http.statusCode == 429 ? "rate_limited" : "network"
            let code = (object?["error"] as? [String: Any])?["code"] as? String ?? fallbackCode
            throw RemoteAPIError(code: code, status: http.statusCode)
        }
        return try await Task.detached(priority: .userInitiated) {
            try JSONDecoder().decode(RemoteResponse<T>.self, from: data).data
        }.value
    }
}

/// Reads an already-persisted legacy macOS host E2EE secret key without generating
/// a new one, enabling seamless identity migration into `adeck-daemon`.
enum RemoteLegacyE2EEKeypairMigration {
    private struct StoredKeypair: Decodable {
        let v: Int
        let secret_key_b64: String
    }

    private static var fileURL: URL {
        let fm = FileManager.default
        let base = (try? fm.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        )) ?? fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return base
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "dev.adeck.mac", isDirectory: true)
            .appendingPathComponent("remote-access", isDirectory: true)
            .appendingPathComponent("e2ee-keypair.json", isDirectory: false)
    }

    static func loadExistingSecretKeyBase64() -> String? {
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let stored = try? JSONDecoder().decode(StoredKeypair.self, from: data),
              stored.v == 1,
              let decoded = Data(base64Encoded: stored.secret_key_b64),
              decoded.count == 32 else {
            return nil
        }
        return stored.secret_key_b64
    }
}

#endif
