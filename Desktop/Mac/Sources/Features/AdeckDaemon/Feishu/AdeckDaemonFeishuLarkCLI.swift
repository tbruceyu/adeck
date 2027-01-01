#if os(macOS)
import Foundation
import os.log

struct AdeckDaemonFeishuBotIdentity: Codable, Equatable, Sendable {
    let openID: String
    let appName: String?
}

enum AdeckDaemonFeishuBrand: String, CaseIterable, Codable, Sendable {
    case feishu
    case lark

    var consoleBaseURL: String {
        switch self {
        case .feishu: "https://open.feishu.cn"
        case .lark: "https://open.larksuite.com"
        }
    }

    func authConsoleURL(appID: String) -> URL? {
        let trimmed = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return URL(string: "\(consoleBaseURL)/app/\(trimmed)/auth")
    }
}

struct AdeckDaemonFeishuProfileSummary: Equatable, Identifiable, Sendable {
    var id: String { name }
    let name: String
    let appID: String
    let brand: String
    let active: Bool
}

struct AdeckDaemonFeishuAppConfig: Equatable, Sendable {
    let appID: String
    let brand: String
    let profile: String
}

struct AdeckDaemonFeishuScopeAudit: Equatable, Sendable {
    static let requiredTenantScopes: [String] = [
        "im:message:send_as_bot",
        "im:message.p2p_msg:readonly",
        "im:message.group_at_msg:readonly",
        "application:bot.basic_info:read",
        "im:message.reactions:write_only",
        "cardkit:card:write",
    ]
    static let slashCommandWriteScope = "application:app_slash_command:write"

    let grantedTenantScopes: Set<String>
    let pendingTenantScopes: Set<String>

    var missingRequiredScopes: [String] {
        Self.requiredTenantScopes.filter { scope in
            if scope == "im:message.reactions:write_only" {
                return !grantedTenantScopes.contains(scope)
                    && !grantedTenantScopes.contains("im:message")
            }
            return !grantedTenantScopes.contains(scope)
        }
    }

    var grantedRequiredCount: Int {
        Self.requiredTenantScopes.count - missingRequiredScopes.count
    }

    var allRequiredGranted: Bool {
        missingRequiredScopes.isEmpty
    }

    var canRegisterSlashCommands: Bool {
        grantedTenantScopes.contains(Self.slashCommandWriteScope)
    }
}

struct AdeckDaemonFeishuSlashCommandSpec: Equatable, Sendable {
    let command: String
    let englishDescription: String
    let chineseDescription: String

    static let adeckDaemonDefaults: [AdeckDaemonFeishuSlashCommandSpec] = [
        .init(
            command: "status",
            englishDescription: "Show AdeckDaemon active dispatches and approvals",
            chineseDescription: "查看 AdeckDaemon 活跃派发与待处理审批"
        ),
        .init(
            command: "confirm",
            englishDescription: "Approve the latest pending permission or request",
            chineseDescription: "批准最新的待确认权限或请求"
        ),
        .init(
            command: "cancel",
            englishDescription: "Deny pending approval or stop the active dispatch",
            chineseDescription: "拒绝待确认审批或停止当前运行任务"
        ),
        .init(
            command: "new",
            englishDescription: "Start a new isolated AdeckDaemon session",
            chineseDescription: "开启新的独立 AdeckDaemon 会话"
        ),
        .init(
            command: "sessions",
            englishDescription: "List recent isolated AdeckDaemon sessions",
            chineseDescription: "列出最近的 AdeckDaemon 会话"
        ),
        .init(
            command: "switch",
            englishDescription: "Switch to a session number from /sessions",
            chineseDescription: "切换到 /sessions 中的指定会话"
        ),
        .init(
            command: "targets",
            englishDescription: "List local and SSH execution targets",
            chineseDescription: "列出本地与 SSH 执行目标"
        ),
        .init(
            command: "help",
            englishDescription: "Show AdeckDaemon Feishu command help",
            chineseDescription: "显示 AdeckDaemon 飞书指令说明"
        ),
    ]
}

struct AdeckDaemonFeishuProvisioningResult: Equatable, Sendable {
    let profile: String
    let appID: String?
    let botName: String?
    let scopeAudit: AdeckDaemonFeishuScopeAudit?
    let appliedPendingScopes: Bool
    let registeredCommandCount: Int
    let totalCommandCount: Int
    let consoleAuthURL: URL?
}

enum AdeckDaemonFeishuCLIInstallState: Equatable, Sendable {
    case idle
    case installing
    case installed
    case failed(String)

    var isInstalling: Bool {
        if case .installing = self { return true }
        return false
    }
}

enum AdeckDaemonFeishuQRSetupState: Equatable, Sendable {
    case idle
    case starting
    case awaitingScan(url: URL, userCode: String?)
    case provisioning(step: String)
    case completed(AdeckDaemonFeishuProvisioningResult)
    case failed(String)

    var isInProgress: Bool {
        switch self {
        case .starting, .awaitingScan, .provisioning:
            return true
        case .idle, .completed, .failed:
            return false
        }
    }
}

final class AdeckDaemonFeishuQRSetupSession: @unchecked Sendable {
    private let executable: URL
    private let profile: String
    private let brand: AdeckDaemonFeishuBrand
    private let language: String
    private let lock = NSLock()
    private var process: Process?
    private var canceled = false
    private var emittedURL = false
    private var combinedOutput = ""

    init(
        executable: URL,
        profile: String,
        brand: AdeckDaemonFeishuBrand,
        language: String
    ) {
        self.executable = executable
        self.profile = profile
        self.brand = brand
        self.language = language
    }

    func start(
        onURL: @escaping @Sendable (URL) -> Void,
        onFinish: @escaping @Sendable (Int32, String) -> Void
    ) {
        let process = AdeckDaemonLarkCLI.configuredProcess(
            executable: executable,
            arguments: AdeckDaemonLarkCLI.qrSetupArguments(
                profile: profile,
                brand: brand,
                language: language
            )
        )
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        let handleChunk: @Sendable (Data) -> Void = { [weak self] chunk in
            guard let self, !chunk.isEmpty,
                  let text = String(data: chunk, encoding: .utf8) else { return }
            let urlToEmit: URL? = self.lock.withLock {
                guard !self.canceled else { return nil }
                self.combinedOutput.append(text)
                guard !self.emittedURL,
                      let found = AdeckDaemonLarkCLI.extractSetupVerificationURL(from: self.combinedOutput) else {
                    return nil
                }
                self.emittedURL = true
                return found
            }
            if let urlToEmit {
                onURL(urlToEmit)
            }
        }

        stdoutPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                handleChunk(data)
            }
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            if data.isEmpty {
                handle.readabilityHandler = nil
            } else {
                handleChunk(data)
            }
        }

        process.terminationHandler = { [weak self] terminated in
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            let tailStdout = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
            let tailStderr = stderrPipe.fileHandleForReading.readDataToEndOfFile()
            if !tailStdout.isEmpty { handleChunk(tailStdout) }
            if !tailStderr.isEmpty { handleChunk(tailStderr) }
            guard let self else { return }
            let snapshot: (canceled: Bool, output: String) = self.lock.withLock {
                self.process = nil
                return (self.canceled, self.combinedOutput)
            }
            guard !snapshot.canceled else { return }
            onFinish(terminated.terminationStatus, snapshot.output)
        }

        let started = lock.withLock { () -> Bool in
            guard !canceled else { return false }
            self.process = process
            return true
        }
        guard started else { return }

        do {
            try process.run()
        } catch {
            stdoutPipe.fileHandleForReading.readabilityHandler = nil
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            lock.withLock { self.process = nil }
            onFinish(-1, error.localizedDescription)
        }
    }

    func cancel() {
        let running: Process? = lock.withLock {
            canceled = true
            let current = process
            process = nil
            return current
        }
        if let running, running.isRunning {
            running.terminate()
        }
    }
}

struct AdeckDaemonLarkCLIResult: Sendable {
    let status: Int32
    let stdout: Data
    let stderr: Data
}

enum AdeckDaemonLarkCLIError: LocalizedError {
    case executableNotFound
    case launch(String)
    case failed(Int32, String)
    case invalidResponse

    var errorDescription: String? {
        switch self {
        case .executableNotFound:
            String(localized: "lark-cli was not found.")
        case .launch(let message):
            message
        case .failed(_, let message):
            message
        case .invalidResponse:
            String(localized: "Invalid lark-cli response.")
        }
    }
}

enum AdeckDaemonLarkCLI {
    static var defaultProfile: String {
        #if DEBUG
        return "adeck-daemon-feishu-debug"
        #else
        return "adeck-daemon-feishu"
        #endif
    }

    private static let environmentOverrides = [
        "LARKSUITE_CLI_NO_UPDATE_NOTIFIER": "1",
        "LARKSUITE_CLI_NO_SKILLS_NOTIFIER": "1",
    ]

    static let npmInstallCommand = "npm install -g @larksuite/cli"
    static let brewAndNpmInstallCommand = "brew install node && npm install -g @larksuite/cli"
    static let officialDocsURL = URL(string: "https://github.com/larksuite/cli")!

    private static let fallbackSearchPaths = [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/usr/bin",
        "/bin",
        "/usr/sbin",
        "/sbin",
    ]

    static func resolveExecutable(preferredPath: String?) -> URL? {
        var candidates: [String] = []
        if let preferredPath, !preferredPath.isEmpty { candidates.append(preferredPath) }
        candidates += searchDirectories().map { "\($0)/lark-cli" }
        return candidates.lazy.compactMap { value -> URL? in
            guard value.hasPrefix("/") else { return nil }
            let url = URL(fileURLWithPath: value)
            guard isExecutableRegularFile(url) else { return nil }
            return unwrapNativeBinary(for: url)
        }.first
    }

    static func resolveNPMExecutable() -> URL? {
        searchDirectories().lazy.compactMap { dir -> URL? in
            let url = URL(fileURLWithPath: "\(dir)/npm")
            guard isExecutableRegularFile(url) else { return nil }
            return url
        }.first
    }

    private static func searchDirectories() -> [String] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        var dirs: [String] = [
            "/opt/homebrew/bin",
            "/usr/local/bin",
            "\(home)/.local/bin",
            "\(home)/.volta/bin",
            "\(home)/.npm-global/bin",
            "\(home)/.asdf/shims",
            "\(home)/.local/share/mise/shims",
        ]
        let nvmRoot = URL(fileURLWithPath: "\(home)/.nvm/versions/node", isDirectory: true)
        if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvmRoot.path) {
            let sorted = versions.sorted { $0.localizedStandardCompare($1) == .orderedDescending }
            dirs += sorted.map { "\(nvmRoot.path)/\($0)/bin" }
        }
        let path = ProcessInfo.processInfo.environment["PATH"] ?? ""
        for entry in path.split(separator: ":").map(String.init) where !entry.isEmpty && !dirs.contains(entry) {
            dirs.append(entry)
        }
        return dirs
    }

    /// `@larksuite/cli` installs a Node.js shim (`.../scripts/run.js` using `#!/usr/bin/env node`)
    /// that spawns the real native binary at `../bin/lark-cli`. Executing the native binary
    /// directly avoids GUI `PATH` issues (`env: node: No such file or directory`) and prevents
    /// orphaned grandchild processes when `SIGTERM` cancels a streaming command.
    static func unwrapNativeBinary(for url: URL) -> URL {
        let resolved = url.resolvingSymlinksInPath()
        let parentDir = resolved.deletingLastPathComponent()
        if resolved.lastPathComponent == "run.js",
           parentDir.lastPathComponent == "scripts" {
            let nativeBinary = parentDir
                .deletingLastPathComponent()
                .appendingPathComponent("bin/lark-cli")
            if isExecutableRegularFile(nativeBinary) {
                return nativeBinary
            }
        }
        return url
    }

    private static func isExecutableRegularFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory),
              !isDirectory.boolValue,
              FileManager.default.isExecutableFile(atPath: url.path) else {
            return false
        }
        return true
    }

    static func enrichedPATH(
        existing: String?,
        homeDirectory: String? = nil,
        prependedDirectory: String? = nil
    ) -> String {
        var entries: [String] = []
        if let prependedDirectory, !prependedDirectory.isEmpty {
            entries.append(prependedDirectory)
        }
        for dir in (existing ?? "").split(separator: ":").map(String.init)
            where !dir.isEmpty && !entries.contains(dir) {
            entries.append(dir)
        }
        var extras = fallbackSearchPaths
        if let home = homeDirectory ?? ProcessInfo.processInfo.environment["HOME"], !home.isEmpty {
            extras.insert("\(home)/.local/bin", at: 2)
        }
        for dir in extras where !entries.contains(dir) {
            entries.append(dir)
        }
        return entries.joined(separator: ":")
    }

    static func configuredProcess(executable: URL, arguments: [String]) -> Process {
        let resolvedExecutable = unwrapNativeBinary(for: executable)
        let process = Process()
        process.executableURL = resolvedExecutable
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment.merging(
            environmentOverrides,
            uniquingKeysWith: { _, new in new }
        )
        environment["PATH"] = enrichedPATH(
            existing: environment["PATH"],
            prependedDirectory: executable.deletingLastPathComponent().path
        )
        process.environment = environment
        return process
    }

    static func installLarkCLI(npmExecutable: URL) async throws {
        let result = try await run(
            executable: npmExecutable,
            arguments: ["install", "-g", "@larksuite/cli"]
        )
        guard result.status == 0 else {
            let stderrText = String(data: result.stderr.prefix(16_384), encoding: .utf8) ?? ""
            let stdoutText = String(data: result.stdout.prefix(16_384), encoding: .utf8) ?? ""
            let detail = stderrText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? stdoutText
                : stderrText
            throw AdeckDaemonLarkCLIError.failed(result.status, detail)
        }
    }

    static func fetchCLIVersion(executable: URL) async -> String? {
        guard let result = try? await run(
            executable: executable,
            arguments: ["--version"]
        ), result.status == 0 else {
            return nil
        }
        return parseCLIVersion(from: result.stdout)
    }

    static func parseCLIVersion(from data: Data) -> String? {
        guard let raw = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !raw.isEmpty else {
            return nil
        }
        if let line = raw.components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespacesAndNewlines),
           !line.isEmpty {
            return line
        }
        return nil
    }

    static func run(
        executable: URL,
        arguments: [String],
        stdin: Data? = nil
    ) async throws -> AdeckDaemonLarkCLIResult {
        try await Task.detached(priority: .userInitiated) {
            let process = configuredProcess(executable: executable, arguments: arguments)
            let input = Pipe()
            let output = Pipe()
            let error = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = error
            do {
                try process.run()
            } catch {
                throw AdeckDaemonLarkCLIError.launch(error.localizedDescription)
            }
            async let stdout = Task.detached(priority: .utility) {
                output.fileHandleForReading.readDataToEndOfFile()
            }.value
            async let stderr = Task.detached(priority: .utility) {
                error.fileHandleForReading.readDataToEndOfFile()
            }.value
            if let stdin {
                try input.fileHandleForWriting.write(contentsOf: stdin)
            }
            try? input.fileHandleForWriting.close()
            process.waitUntilExit()
            let (stdoutData, stderrData) = await (stdout, stderr)
            return AdeckDaemonLarkCLIResult(
                status: process.terminationStatus,
                stdout: stdoutData,
                stderr: stderrData
            )
        }.value
    }

    static func initializeProfile(
        executable: URL,
        profile: String,
        appID: String,
        appSecret: String,
        brand: AdeckDaemonFeishuBrand = .feishu
    ) async throws {
        let result = try await run(
            executable: executable,
            arguments: [
                "config", "init",
                "--name", profile,
                "--app-id", appID,
                "--app-secret-stdin",
                "--brand", brand.rawValue,
                "--force-init",
            ],
            stdin: Data((appSecret + "\n").utf8)
        )
        guard result.status == 0 else {
            let message = String(data: result.stderr.prefix(16_384), encoding: .utf8) ?? ""
            throw AdeckDaemonLarkCLIError.failed(result.status, message)
        }
    }

    static func qrSetupArguments(
        profile: String,
        brand: AdeckDaemonFeishuBrand,
        language: String
    ) -> [String] {
        [
            "config", "init",
            "--new",
            "--name", profile,
            "--brand", brand.rawValue,
            "--lang", language,
            "--force-init",
        ]
    }

    /// Extract the opaque verification URL emitted by `lark-cli config init --new`
    /// without altering any query parameters or encoding.
    static func extractSetupVerificationURL(from text: String) -> URL? {
        guard let regex = try? NSRegularExpression(pattern: #"https://[^\s"'<>]+"#) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, range: range).compactMap { match -> URL? in
            guard let swiftRange = Range(match.range, in: text) else { return nil }
            let raw = String(text[swiftRange]).trimmingCharacters(
                in: CharacterSet(charactersIn: ".,;)]}>\"'")
            )
            return URL(string: raw)
        }
        if let preferred = matches.first(where: { url in
            let host = (url.host ?? "").lowercased()
            return url.path.contains("/page/cli")
                || host.contains("feishu.cn")
                || host.contains("larksuite.com")
                || host.contains("larkoffice.com")
        }) {
            return preferred
        }
        return matches.first
    }

    static func extractUserCode(from url: URL) -> String? {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let code = components.queryItems?.first(where: { $0.name == "user_code" })?.value,
              !code.isEmpty else {
            return nil
        }
        return code
    }

    /// Extract the first balanced top-level JSON object or array from CLI output that may
    /// include non-JSON status banners before or after the payload.
    static func extractJSONData(from data: Data) -> Data? {
        if (try? JSONSerialization.jsonObject(with: data)) != nil {
            return data
        }
        let bytes = Array(data)
        guard let start = bytes.firstIndex(where: { $0 == UInt8(ascii: "{") || $0 == UInt8(ascii: "[") }) else {
            return nil
        }
        let openChar = bytes[start]
        let closeChar: UInt8 = openChar == UInt8(ascii: "{") ? UInt8(ascii: "}") : UInt8(ascii: "]")
        var depth = 0
        var inString = false
        var escaped = false
        for index in start..<bytes.count {
            let byte = bytes[index]
            if inString {
                if escaped {
                    escaped = false
                } else if byte == UInt8(ascii: "\\") {
                    escaped = true
                } else if byte == UInt8(ascii: "\"") {
                    inString = false
                }
                continue
            }
            if byte == UInt8(ascii: "\"") {
                inString = true
            } else if byte == openChar {
                depth += 1
            } else if byte == closeChar {
                depth -= 1
                if depth == 0 {
                    return Data(bytes[start...index])
                }
            }
        }
        return nil
    }

    static func listProfiles(executable: URL) async -> [AdeckDaemonFeishuProfileSummary] {
        guard let result = try? await run(
            executable: executable,
            arguments: ["profile", "list"]
        ), result.status == 0 else {
            return []
        }
        return parseProfiles(from: result.stdout)
    }

    static func parseProfiles(from data: Data) -> [AdeckDaemonFeishuProfileSummary] {
        guard let jsonData = extractJSONData(from: data),
              let array = try? JSONSerialization.jsonObject(with: jsonData) as? [[String: Any]] else {
            return []
        }
        return array.compactMap { item in
            guard let name = item["name"] as? String, !name.isEmpty else { return nil }
            let appID = item["appId"] as? String ?? ""
            let brand = item["brand"] as? String ?? "feishu"
            let active = (item["active"] as? Bool) ?? false
            return AdeckDaemonFeishuProfileSummary(
                name: name,
                appID: appID,
                brand: brand,
                active: active
            )
        }
    }

    static func fetchProfileConfig(
        executable: URL,
        profile: String
    ) async -> AdeckDaemonFeishuAppConfig? {
        guard let result = try? await run(
            executable: executable,
            arguments: ["config", "show", "--profile", profile]
        ), result.status == 0 else {
            return nil
        }
        return parseConfigShow(from: result.stdout)
    }

    static func parseConfigShow(from data: Data) -> AdeckDaemonFeishuAppConfig? {
        guard let jsonData = extractJSONData(from: data),
              let object = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              let appID = object["appId"] as? String,
              !appID.isEmpty else {
            return nil
        }
        return AdeckDaemonFeishuAppConfig(
            appID: appID,
            brand: (object["brand"] as? String) ?? "feishu",
            profile: (object["profile"] as? String) ?? appID
        )
    }

    static func fetchScopeAudit(
        executable: URL,
        profile: String
    ) async -> AdeckDaemonFeishuScopeAudit? {
        guard let result = try? await run(
            executable: executable,
            arguments: [
                "api", "GET", "/open-apis/application/v6/scopes",
                "--as", "bot",
                "--profile", profile,
            ]
        ), result.status == 0 else {
            return nil
        }
        return parseScopeAudit(from: result.stdout)
    }

    static func parseScopeAudit(from data: Data) -> AdeckDaemonFeishuScopeAudit? {
        guard let jsonData = extractJSONData(from: data),
              let object = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            return nil
        }
        let scopesArray = ((object["data"] as? [String: Any])?["scopes"] as? [[String: Any]])
            ?? (object["scopes"] as? [[String: Any]])
        guard let scopesArray else { return nil }
        var granted: Set<String> = []
        var pending: Set<String> = []
        for entry in scopesArray {
            guard let scopeName = entry["scope_name"] as? String,
                  !scopeName.isEmpty,
                  let scopeType = entry["scope_type"] as? String,
                  scopeType == "tenant" else {
                continue
            }
            let grantStatus = (entry["grant_status"] as? Int)
                ?? (entry["grant_status"] as? NSNumber)?.intValue
                ?? 0
            if grantStatus == 1 {
                granted.insert(scopeName)
            } else {
                pending.insert(scopeName)
            }
        }
        return AdeckDaemonFeishuScopeAudit(
            grantedTenantScopes: granted,
            pendingTenantScopes: pending
        )
    }

    static func applyPendingScopes(
        executable: URL,
        profile: String
    ) async -> Bool {
        guard let result = try? await run(
            executable: executable,
            arguments: [
                "api", "POST", "/open-apis/application/v6/scopes/apply",
                "--as", "bot",
                "--profile", profile,
            ]
        ) else {
            return false
        }
        return result.status == 0
    }

    static func registerAdeckDaemonSlashCommands(
        executable: URL,
        profile: String,
        commands: [AdeckDaemonFeishuSlashCommandSpec] = AdeckDaemonFeishuSlashCommandSpec.adeckDaemonDefaults
    ) async -> Int {
        var synced = 0
        for spec in commands {
            let result = try? await run(
                executable: executable,
                arguments: [
                    "application", "+slash-command-create",
                    "--as", "bot",
                    "--profile", profile,
                    "--command", spec.command,
                    "--description", spec.englishDescription,
                    "--description-i18n", "zh_cn=\(spec.chineseDescription)",
                    "--force",
                ]
            )
            if result?.status == 0 {
                synced += 1
            }
        }
        return synced
    }

    static func fetchBotIdentity(
        executable: URL,
        profile: String,
        appID: String? = nil
    ) async -> AdeckDaemonFeishuBotIdentity? {
        var botInfo: AdeckDaemonFeishuBotIdentity?
        if let result = try? await run(
            executable: executable,
            arguments: [
                "api", "GET", "/open-apis/bot/v3/info",
                "--as", "bot",
                "--profile", profile,
            ]
        ), result.status == 0 {
            botInfo = parseBotIdentity(from: result.stdout)
        }

        let trimmedBotName = botInfo?.appName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let botInfo, !trimmedBotName.isEmpty {
            return botInfo
        }

        // Feishu's /open-apis/bot/v3/info puts `bot` at the top level rather than inside `data`,
        // which `lark-cli api` strips to `data: {}`. Fall back to the Application v6 endpoint.
        let resolvedAppID: String?
        if let provided = appID?.trimmingCharacters(in: .whitespacesAndNewlines), !provided.isEmpty {
            resolvedAppID = provided
        } else {
            resolvedAppID = await fetchProfileConfig(executable: executable, profile: profile)?.appID
        }

        guard let resolvedAppID, !resolvedAppID.isEmpty else {
            return botInfo
        }

        let lang = Locale.preferredLanguages.first?.lowercased().hasPrefix("zh") == true
            ? "zh_cn"
            : "en_us"
        let paramsJSON = #"{"lang":"\#(lang)"}"#
        guard let appResult = try? await run(
            executable: executable,
            arguments: [
                "api", "GET", "/open-apis/application/v6/applications/\(resolvedAppID)",
                "--params", paramsJSON,
                "--as", "bot",
                "--profile", profile,
            ]
        ), appResult.status == 0,
              let appName = parseApplicationBotName(from: appResult.stdout) else {
            return botInfo
        }

        return AdeckDaemonFeishuBotIdentity(
            openID: botInfo?.openID ?? "",
            appName: appName
        )
    }

    static func parseApplicationBotName(from data: Data) -> String? {
        guard let jsonData = extractJSONData(from: data),
              let object = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            return nil
        }
        let app: [String: Any]?
        if let nested = (object["data"] as? [String: Any])?["app"] as? [String: Any] {
            app = nested
        } else if let direct = object["app"] as? [String: Any] {
            app = direct
        } else {
            app = nil
        }
        guard let app else { return nil }
        if let appName = (app["app_name"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !appName.isEmpty {
            return appName
        }
        if let localizedEntries = app["i18n"] as? [[String: Any]] {
            for entry in localizedEntries {
                if let name = (entry["name"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                   !name.isEmpty {
                    return name
                }
            }
        }
        return nil
    }

    static func parseBotIdentity(from data: Data) -> AdeckDaemonFeishuBotIdentity? {
        guard let jsonData = extractJSONData(from: data),
              let object = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] else {
            return nil
        }
        let bot: [String: Any]?
        if let nested = (object["data"] as? [String: Any])?["bot"] as? [String: Any] {
            bot = nested
        } else if let direct = object["bot"] as? [String: Any] {
            bot = direct
        } else if let dataObject = object["data"] as? [String: Any],
                  dataObject["open_id"] is String {
            // `lark-cli api GET /open-apis/bot/v3/info` unwraps `bot` directly into `data`.
            bot = dataObject
        } else if object["open_id"] is String {
            bot = object
        } else {
            bot = nil
        }
        guard let bot,
              let openID = (bot["open_id"] as? String)?
                  .trimmingCharacters(in: .whitespacesAndNewlines),
              !openID.isEmpty else {
            return nil
        }
        let appName = (bot["app_name"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return AdeckDaemonFeishuBotIdentity(
            openID: openID,
            appName: appName?.isEmpty == true ? nil : appName
        )
    }
}
#endif
