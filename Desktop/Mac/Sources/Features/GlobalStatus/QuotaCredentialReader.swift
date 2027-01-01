#if os(macOS)
import Foundation

/// Parsed Claude Code OAuth credential fields (strictly read-only; refresh token
/// is intentionally never read or sent).
struct ClaudeOAuthCredential: Equatable, Sendable {
    let accessToken: String
    let expiresAt: Date?
    let subscriptionType: String?
    let rateLimitTier: String?
}

/// Discovers local CLI/IDE credentials off the main thread without triggering
/// interactive macOS Keychain prompts or ever logging secret values.
final class QuotaCredentialReader: @unchecked Sendable {
    static let shared = QuotaCredentialReader()

    private static let maxSecurityOutputBytes = 64 * 1024

    private let lock = NSLock()
    private var negativeKeychainServices: Set<String> = []

    /// Clears cached Keychain misses before an explicit user-triggered refresh.
    func clearNegativeCache() {
        lock.lock()
        negativeKeychainServices.removeAll()
        lock.unlock()
    }

    // MARK: - Keychain

    /// Reads a generic password via `/usr/bin/security` on a background thread.
    /// Using `/usr/bin/security` avoids macOS Keychain ACL prompts on items
    /// created by external CLIs (`claude`, `cursor-agent`).
    func readKeychainPassword(
        service: String,
        timeout: TimeInterval = 3.0
    ) async -> String? {
        let isCachedNegative: Bool = lock.withLock {
            negativeKeychainServices.contains(service)
        }
        guard !isCachedNegative else { return nil }

        let result = await runSecurityLookup(service: service, timeout: timeout)
        if result == nil {
            lock.withLock {
                _ = negativeKeychainServices.insert(service)
            }
        }
        return result
    }

    private func runSecurityLookup(
        service: String,
        timeout: TimeInterval
    ) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
                process.arguments = ["find-generic-password", "-s", service, "-w"]
                process.standardInput = FileHandle.nullDevice

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                let bufferLock = NSLock()
                var stdoutData = Data()
                var finished = false

                stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    guard !chunk.isEmpty else {
                        handle.readabilityHandler = nil
                        return
                    }
                    bufferLock.lock()
                    if stdoutData.count < Self.maxSecurityOutputBytes {
                        let remaining = Self.maxSecurityOutputBytes - stdoutData.count
                        stdoutData.append(chunk.prefix(remaining))
                    }
                    bufferLock.unlock()
                }
                stderrPipe.fileHandleForReading.readabilityHandler = { handle in
                    let chunk = handle.availableData
                    if chunk.isEmpty {
                        handle.readabilityHandler = nil
                    }
                }

                let finishOnce: (String?) -> Void = { value in
                    bufferLock.lock()
                    if finished {
                        bufferLock.unlock()
                        return
                    }
                    finished = true
                    bufferLock.unlock()

                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    continuation.resume(returning: value)
                }

                process.terminationHandler = { proc in
                    // Detach readability handlers before draining residual pipe bytes
                    // so only one reader accesses the file descriptor.
                    stdoutPipe.fileHandleForReading.readabilityHandler = nil
                    stderrPipe.fileHandleForReading.readabilityHandler = nil
                    let remaining = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                    bufferLock.lock()
                    if !remaining.isEmpty, stdoutData.count < Self.maxSecurityOutputBytes {
                        let room = Self.maxSecurityOutputBytes - stdoutData.count
                        stdoutData.append(remaining.prefix(room))
                    }
                    let captured = stdoutData
                    bufferLock.unlock()

                    guard proc.terminationStatus == 0,
                          let text = String(data: captured, encoding: .utf8)?
                              .trimmingCharacters(in: .whitespacesAndNewlines),
                          !text.isEmpty else {
                        finishOnce(nil)
                        return
                    }
                    finishOnce(text)
                }

                do {
                    try process.run()
                } catch {
                    finishOnce(nil)
                    return
                }

                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                    guard process.isRunning else { return }
                    let pid = process.processIdentifier
                    process.terminate()
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.3) {
                        if process.isRunning, pid > 0 {
                            kill(pid, SIGKILL)
                        }
                    }
                    finishOnce(nil)
                }
            }
        }
    }

    // MARK: - Cursor Credentials

    func readCursorAccessToken(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) async -> String? {
        if let keychainToken = await readKeychainPassword(service: "cursor-access-token"),
           !keychainToken.isEmpty {
            return keychainToken
        }

        let authJSONPath = homeDirectory
            .appendingPathComponent(".config/cursor/auth.json")
            .path
        if let data = FileManager.default.contents(atPath: authJSONPath),
           let token = Self.parseCursorAuthJSON(data) {
            return token
        }

        let vscdbPath = homeDirectory
            .appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb")
            .path
        if let token = await AdeckDaemonAgentClient.cursorAuthToken(vscdbPath: vscdbPath) {
            return token
        }

        return nil
    }

    static func parseCursorAuthJSON(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        for key in ["accessToken", "access_token", "token"] {
            if let value = json[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, !trimmed.hasPrefix("cursor-safe-storage:") {
                    return trimmed
                }
            }
        }
        return nil
    }

    static func readCursorTokenFromSQLite(path: String) async -> String? {
        await AdeckDaemonAgentClient.cursorAuthToken(vscdbPath: path)
    }

    /// Decodes the JWT payload `sub` claim and strips any provider prefix before `|`
    /// (e.g. `auth0|user_01ABC` -> `user_01ABC`).
    static func extractJWTSubjectID(from token: String) -> String? {
        let segments = token.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2 else { return nil }
        var base64 = String(segments[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let payloadData = Data(base64Encoded: base64),
              let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
              let sub = json["sub"] as? String else {
            return nil
        }
        let cleaned = sub.split(separator: "|").last.map(String.init) ?? sub
        let trimmed = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    // MARK: - Claude Credentials

    func readClaudeCredential(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) async -> ClaudeOAuthCredential? {
        let credentialsURL = homeDirectory.appendingPathComponent(".claude/.credentials.json")
        if let data = FileManager.default.contents(atPath: credentialsURL.path),
           let parsed = Self.parseClaudeCredentialsJSON(data) {
            return parsed
        }

        if let raw = await readKeychainPassword(service: "Claude Code-credentials"),
           let data = raw.data(using: .utf8),
           let parsed = Self.parseClaudeCredentialsJSON(data) {
            return parsed
        }

        return nil
    }

    static func parseClaudeCredentialsJSON(_ data: Data) -> ClaudeOAuthCredential? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let oauth = (root["claudeAiOauth"] as? [String: Any]) ?? root
        guard let rawToken = oauth["accessToken"] as? String ?? oauth["access_token"] as? String else {
            return nil
        }
        let token = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else { return nil }

        let expiresAt: Date?
        if let number = oauth["expiresAt"] as? NSNumber ?? oauth["expires_at"] as? NSNumber {
            let value = number.doubleValue
            if value > 1_000_000_000_000 {
                expiresAt = Date(timeIntervalSince1970: value / 1000.0)
            } else if value > 0 {
                expiresAt = Date(timeIntervalSince1970: value)
            } else {
                expiresAt = nil
            }
        } else if let str = oauth["expiresAt"] as? String ?? oauth["expires_at"] as? String {
            expiresAt = AgentRFC3339Parser.parse(str)
        } else {
            expiresAt = nil
        }

        let subscriptionType = oauth["subscriptionType"] as? String
            ?? oauth["subscription_type"] as? String
        let rateLimitTier = oauth["rateLimitTier"] as? String
            ?? oauth["rate_limit_tier"] as? String

        return ClaudeOAuthCredential(
            accessToken: token,
            expiresAt: expiresAt,
            subscriptionType: subscriptionType,
            rateLimitTier: rateLimitTier
        )
    }
}
#endif
