import Foundation
import Yams

public struct AgentDefinition: Equatable, Sendable {
    public struct Provider: Equatable, Sendable {
        public let defaultID: String
        public let allowedIDs: [String]
    }

    public struct Model: Equatable, Sendable {
        public let defaultID: String
    }

    public struct Reasoning: Equatable, Sendable {
        public enum Mode: String, Sendable {
            case adaptive
            case fixed
        }

        public enum Effort: String, Sendable {
            case low
            case medium
            case high
            case xhigh
            case max
        }

        public let mode: Mode
        public let effort: Effort
    }

    public struct Execution: Equatable, Sendable {
        public enum Mode: String, Sendable {
            case managed
            case autonomous
        }

        public let mode: Mode
    }

    public struct Notifications: Equatable, Sendable {
        public enum Policy: String, Sendable {
            case inherit
            case always
            case never
        }

        public let policy: Policy
    }

    public enum Role: String, Sendable {
        case worker
        case reviewer
        case coordinator
    }

    public let id: String
    public let name: String
    public let role: Role
    public let provider: Provider
    public let model: Model
    public let reasoning: Reasoning
    public let execution: Execution
    public let notifications: Notifications
    public let prompt: String
    public let source: AgentDefinitionSource
}

public struct AgentDefinitionSource: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case project
        case projectCompatibility
        case global
        case globalCompatibility
    }

    public let kind: Kind
    public let directoryName: String
    public let fileURL: URL
}

public struct AgentDefinitionDiagnostic: Error, Equatable, Sendable {
    public enum Code: String, Error, Sendable {
        case directoryUnreadable
        case filenameInvalid
        case fileNotRegular
        case fileTooLarge
        case fileUnreadable
        case invalidUTF8
        case frontmatterMissing
        case frontmatterUnterminated
        case yamlInvalid
        case frontmatterNotMapping
        case forbiddenExecutionField
        case fieldUnknown
        case fieldMissing
        case fieldTypeInvalid
        case schemaUnsupported
        case idInvalid
        case filenameIDMismatch
        case nameInvalid
        case roleInvalid
        case providerInvalid
        case providerDuplicate
        case providerDefaultNotAllowed
        case modelInvalid
        case reasoningModeInvalid
        case reasoningEffortInvalid
        case reasoningEffortUnsupported
        case executionModeInvalid
        case notificationPolicyInvalid
        case promptEmpty
        case shadowedByHigherPrecedence
        case blockedByInvalidHigherPrecedence
    }

    public let code: Code
    public let source: AgentDefinitionSource
    public let field: String?
}

public struct AgentDefinitionCatalogResult: Equatable, Sendable {
    public let definitions: [AgentDefinition]
    public let diagnostics: [AgentDefinitionDiagnostic]
}

public struct AgentDefinitionCatalog {
    public static let schemaV1 = "adeck.dev/agent/v1"
    public static let maximumFileSize = 256 * 1024

    public static let projectCompatibilityDirectories = [
        ".claude/agents",
        ".codex/agents",
        ".gemini/agents",
        ".cursor/agents",
        ".opencode/agents",
        ".github/agents",
        ".agents/agents",
    ]

    public static let globalCompatibilityDirectories = [
        ".claude/agents",
        ".codex/agents",
        ".gemini/agents",
        ".cursor/agents",
        ".config/opencode/agents",
    ]

    private let projectDirectory: URL
    private let homeDirectory: URL
    private let fileManager: FileManager

    public init(
        projectDirectory: URL = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true),
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        fileManager: FileManager = .default
    ) {
        self.projectDirectory = projectDirectory.standardizedFileURL
        self.homeDirectory = homeDirectory.standardizedFileURL
        self.fileManager = fileManager
    }

    public func load() -> AgentDefinitionCatalogResult {
        var definitions: [AgentDefinition] = []
        var diagnostics: [AgentDefinitionDiagnostic] = []
        var owners: [String: Bool] = [:]

        for layer in discoveryLayers() {
            let candidates: [URL]
            do {
                candidates = try markdownFiles(in: layer.url)
            } catch {
                guard fileManager.fileExists(atPath: layer.url.path) else { continue }
                diagnostics.append(diagnostic(.directoryUnreadable, layer: layer, fileURL: layer.url))
                continue
            }

            for fileURL in candidates {
                let collisionKey = fileURL.deletingPathExtension().lastPathComponent.lowercased()
                let source = source(layer: layer, fileURL: fileURL)
                if let higherLayerWasValid = owners[collisionKey] {
                    diagnostics.append(
                        AgentDefinitionDiagnostic(
                            code: higherLayerWasValid ? .shadowedByHigherPrecedence : .blockedByInvalidHigherPrecedence,
                            source: source,
                            field: nil
                        )
                    )
                    continue
                }

                switch parse(fileURL: fileURL, layer: layer) {
                case .success(let definition):
                    owners[collisionKey] = true
                    definitions.append(definition)
                case .failure(let diagnostic):
                    owners[collisionKey] = false
                    diagnostics.append(diagnostic)
                }
            }
        }

        definitions.sort { $0.id < $1.id }
        return AgentDefinitionCatalogResult(definitions: definitions, diagnostics: diagnostics)
    }

    private struct DiscoveryLayer {
        let kind: AgentDefinitionSource.Kind
        let directoryName: String
        let url: URL
    }

    private func discoveryLayers() -> [DiscoveryLayer] {
        var layers = [
            DiscoveryLayer(
                kind: .project,
                directoryName: ".adeck/agents",
                url: projectDirectory.appendingPathComponent(".adeck/agents", isDirectory: true)
            ),
        ]
        layers += Self.projectCompatibilityDirectories.map {
            DiscoveryLayer(
                kind: .projectCompatibility,
                directoryName: $0,
                url: projectDirectory.appendingPathComponent($0, isDirectory: true)
            )
        }
        layers.append(
            DiscoveryLayer(
                kind: .global,
                directoryName: ".adeck/agents",
                url: homeDirectory.appendingPathComponent(".adeck/agents", isDirectory: true)
            )
        )
        layers += Self.globalCompatibilityDirectories.map {
            DiscoveryLayer(
                kind: .globalCompatibility,
                directoryName: $0,
                url: homeDirectory.appendingPathComponent($0, isDirectory: true)
            )
        }
        return layers
    }

    private func markdownFiles(in directory: URL) throws -> [URL] {
        guard fileManager.fileExists(atPath: directory.path) else { return [] }
        return try fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: []
        )
        .filter { $0.pathExtension == "md" }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func parse(
        fileURL: URL,
        layer: DiscoveryLayer
    ) -> Result<AgentDefinition, AgentDefinitionDiagnostic> {
        let filenameID = fileURL.deletingPathExtension().lastPathComponent
        guard Self.validID(filenameID) else {
            return .failure(diagnostic(.filenameInvalid, layer: layer, fileURL: fileURL, field: "id"))
        }

        do {
            let attributes = try fileManager.attributesOfItem(atPath: fileURL.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else {
                return .failure(diagnostic(.fileNotRegular, layer: layer, fileURL: fileURL))
            }
            if let size = attributes[.size] as? NSNumber, size.intValue > Self.maximumFileSize {
                return .failure(diagnostic(.fileTooLarge, layer: layer, fileURL: fileURL))
            }
        } catch {
            return .failure(diagnostic(.fileUnreadable, layer: layer, fileURL: fileURL))
        }

        let data: Data
        do {
            data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
        } catch {
            return .failure(diagnostic(.fileUnreadable, layer: layer, fileURL: fileURL))
        }
        guard data.count <= Self.maximumFileSize else {
            return .failure(diagnostic(.fileTooLarge, layer: layer, fileURL: fileURL))
        }
        guard let document = String(data: data, encoding: .utf8) else {
            return .failure(diagnostic(.invalidUTF8, layer: layer, fileURL: fileURL))
        }

        let frontmatter: String
        let prompt: String
        switch Self.splitDocument(document) {
        case .success(let parts):
            frontmatter = parts.frontmatter
            prompt = parts.prompt
        case .failure(let code):
            return .failure(diagnostic(code, layer: layer, fileURL: fileURL))
        }

        let loaded: Any
        do {
            guard let node = try Yams.compose(yaml: frontmatter) else {
                return .failure(diagnostic(.frontmatterNotMapping, layer: layer, fileURL: fileURL))
            }
            loaded = node.any
        } catch {
            return .failure(diagnostic(.yamlInvalid, layer: layer, fileURL: fileURL))
        }
        guard let mapping = loaded as? [String: Any] else {
            return .failure(diagnostic(.frontmatterNotMapping, layer: layer, fileURL: fileURL))
        }

        if let forbiddenField = Self.forbiddenField(in: mapping) {
            return .failure(
                diagnostic(.forbiddenExecutionField, layer: layer, fileURL: fileURL, field: forbiddenField)
            )
        }

        return validate(
            mapping: mapping,
            prompt: prompt,
            filenameID: filenameID,
            layer: layer,
            fileURL: fileURL
        )
    }

    private func validate(
        mapping: [String: Any],
        prompt: String,
        filenameID: String,
        layer: DiscoveryLayer,
        fileURL: URL
    ) -> Result<AgentDefinition, AgentDefinitionDiagnostic> {
        let topLevelFields: Set<String> = [
            "schema", "id", "name", "role", "provider", "model", "reasoning", "execution", "notifications",
        ]
        if let unknown = mapping.keys.filter({ !topLevelFields.contains($0) }).sorted().first {
            return .failure(diagnostic(.fieldUnknown, layer: layer, fileURL: fileURL, field: unknown))
        }
        if let missing = topLevelFields.filter({ mapping[$0] == nil }).sorted().first {
            return .failure(diagnostic(.fieldMissing, layer: layer, fileURL: fileURL, field: missing))
        }

        guard let schema = mapping["schema"] as? String else {
            return .failure(diagnostic(.fieldTypeInvalid, layer: layer, fileURL: fileURL, field: "schema"))
        }
        guard schema == Self.schemaV1 else {
            return .failure(diagnostic(.schemaUnsupported, layer: layer, fileURL: fileURL, field: "schema"))
        }

        guard let id = mapping["id"] as? String else {
            return .failure(diagnostic(.fieldTypeInvalid, layer: layer, fileURL: fileURL, field: "id"))
        }
        guard Self.validID(id) else {
            return .failure(diagnostic(.idInvalid, layer: layer, fileURL: fileURL, field: "id"))
        }
        guard id == filenameID else {
            return .failure(diagnostic(.filenameIDMismatch, layer: layer, fileURL: fileURL, field: "id"))
        }

        guard let name = mapping["name"] as? String else {
            return .failure(diagnostic(.fieldTypeInvalid, layer: layer, fileURL: fileURL, field: "name"))
        }
        guard Self.validDisplayName(name) else {
            return .failure(diagnostic(.nameInvalid, layer: layer, fileURL: fileURL, field: "name"))
        }

        guard let roleValue = mapping["role"] as? String else {
            return .failure(diagnostic(.fieldTypeInvalid, layer: layer, fileURL: fileURL, field: "role"))
        }
        guard let role = AgentDefinition.Role(rawValue: roleValue) else {
            return .failure(diagnostic(.roleInvalid, layer: layer, fileURL: fileURL, field: "role"))
        }

        let provider: AgentDefinition.Provider
        switch validateProvider(mapping["provider"], layer: layer, fileURL: fileURL) {
        case .success(let value): provider = value
        case .failure(let issue): return .failure(issue)
        }

        let model: AgentDefinition.Model
        switch validateModel(mapping["model"], layer: layer, fileURL: fileURL) {
        case .success(let value): model = value
        case .failure(let issue): return .failure(issue)
        }

        let reasoning: AgentDefinition.Reasoning
        switch validateReasoning(mapping["reasoning"], layer: layer, fileURL: fileURL) {
        case .success(let value): reasoning = value
        case .failure(let issue): return .failure(issue)
        }

        let execution: AgentDefinition.Execution
        switch validateExecution(mapping["execution"], layer: layer, fileURL: fileURL) {
        case .success(let value): execution = value
        case .failure(let issue): return .failure(issue)
        }

        let notifications: AgentDefinition.Notifications
        switch validateNotifications(mapping["notifications"], layer: layer, fileURL: fileURL) {
        case .success(let value): notifications = value
        case .failure(let issue): return .failure(issue)
        }

        if provider.defaultID == "codex",
           model.defaultID == "gpt-5-codex",
           reasoning.effort != .medium,
           reasoning.effort != .high {
            return .failure(
                diagnostic(
                    .reasoningEffortUnsupported,
                    layer: layer,
                    fileURL: fileURL,
                    field: "reasoning.effort"
                )
            )
        }

        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else {
            return .failure(diagnostic(.promptEmpty, layer: layer, fileURL: fileURL, field: "prompt"))
        }

        return .success(
            AgentDefinition(
                id: id,
                name: name,
                role: role,
                provider: provider,
                model: model,
                reasoning: reasoning,
                execution: execution,
                notifications: notifications,
                prompt: trimmedPrompt,
                source: source(layer: layer, fileURL: fileURL)
            )
        )
    }

    private func validateProvider(
        _ value: Any?,
        layer: DiscoveryLayer,
        fileURL: URL
    ) -> Result<AgentDefinition.Provider, AgentDefinitionDiagnostic> {
        guard let mapping = value as? [String: Any] else {
            return .failure(diagnostic(.fieldTypeInvalid, layer: layer, fileURL: fileURL, field: "provider"))
        }
        if let issue = validateFields(mapping, expected: ["default", "allowed"], prefix: "provider", layer: layer, fileURL: fileURL) {
            return .failure(issue)
        }
        guard let defaultID = mapping["default"] as? String,
              let allowedIDs = mapping["allowed"] as? [String] else {
            return .failure(diagnostic(.fieldTypeInvalid, layer: layer, fileURL: fileURL, field: "provider"))
        }
        guard Self.validProviderID(defaultID),
              !allowedIDs.isEmpty,
              allowedIDs.count <= 16,
              allowedIDs.allSatisfy(Self.validProviderID) else {
            return .failure(diagnostic(.providerInvalid, layer: layer, fileURL: fileURL, field: "provider"))
        }
        guard Set(allowedIDs).count == allowedIDs.count else {
            return .failure(diagnostic(.providerDuplicate, layer: layer, fileURL: fileURL, field: "provider.allowed"))
        }
        guard allowedIDs.contains(defaultID) else {
            return .failure(
                diagnostic(.providerDefaultNotAllowed, layer: layer, fileURL: fileURL, field: "provider.default")
            )
        }
        return .success(.init(defaultID: defaultID, allowedIDs: allowedIDs))
    }

    private func validateModel(
        _ value: Any?,
        layer: DiscoveryLayer,
        fileURL: URL
    ) -> Result<AgentDefinition.Model, AgentDefinitionDiagnostic> {
        guard let mapping = value as? [String: Any] else {
            return .failure(diagnostic(.fieldTypeInvalid, layer: layer, fileURL: fileURL, field: "model"))
        }
        if let issue = validateFields(mapping, expected: ["default"], prefix: "model", layer: layer, fileURL: fileURL) {
            return .failure(issue)
        }
        guard let defaultID = mapping["default"] as? String else {
            return .failure(diagnostic(.fieldTypeInvalid, layer: layer, fileURL: fileURL, field: "model.default"))
        }
        guard Self.validModelID(defaultID) else {
            return .failure(diagnostic(.modelInvalid, layer: layer, fileURL: fileURL, field: "model.default"))
        }
        return .success(.init(defaultID: defaultID))
    }

    private func validateReasoning(
        _ value: Any?,
        layer: DiscoveryLayer,
        fileURL: URL
    ) -> Result<AgentDefinition.Reasoning, AgentDefinitionDiagnostic> {
        guard let mapping = value as? [String: Any] else {
            return .failure(diagnostic(.fieldTypeInvalid, layer: layer, fileURL: fileURL, field: "reasoning"))
        }
        if let issue = validateFields(mapping, expected: ["mode", "effort"], prefix: "reasoning", layer: layer, fileURL: fileURL) {
            return .failure(issue)
        }
        guard let modeValue = mapping["mode"] as? String,
              let effortValue = mapping["effort"] as? String else {
            return .failure(diagnostic(.fieldTypeInvalid, layer: layer, fileURL: fileURL, field: "reasoning"))
        }
        guard let mode = AgentDefinition.Reasoning.Mode(rawValue: modeValue) else {
            return .failure(diagnostic(.reasoningModeInvalid, layer: layer, fileURL: fileURL, field: "reasoning.mode"))
        }
        guard let effort = AgentDefinition.Reasoning.Effort(rawValue: effortValue) else {
            return .failure(
                diagnostic(.reasoningEffortInvalid, layer: layer, fileURL: fileURL, field: "reasoning.effort")
            )
        }
        return .success(.init(mode: mode, effort: effort))
    }

    private func validateExecution(
        _ value: Any?,
        layer: DiscoveryLayer,
        fileURL: URL
    ) -> Result<AgentDefinition.Execution, AgentDefinitionDiagnostic> {
        guard let mapping = value as? [String: Any] else {
            return .failure(diagnostic(.fieldTypeInvalid, layer: layer, fileURL: fileURL, field: "execution"))
        }
        if let issue = validateFields(mapping, expected: ["mode"], prefix: "execution", layer: layer, fileURL: fileURL) {
            return .failure(issue)
        }
        guard let modeValue = mapping["mode"] as? String else {
            return .failure(diagnostic(.fieldTypeInvalid, layer: layer, fileURL: fileURL, field: "execution.mode"))
        }
        guard let mode = AgentDefinition.Execution.Mode(rawValue: modeValue) else {
            return .failure(diagnostic(.executionModeInvalid, layer: layer, fileURL: fileURL, field: "execution.mode"))
        }
        return .success(.init(mode: mode))
    }

    private func validateNotifications(
        _ value: Any?,
        layer: DiscoveryLayer,
        fileURL: URL
    ) -> Result<AgentDefinition.Notifications, AgentDefinitionDiagnostic> {
        guard let mapping = value as? [String: Any] else {
            return .failure(diagnostic(.fieldTypeInvalid, layer: layer, fileURL: fileURL, field: "notifications"))
        }
        if let issue = validateFields(mapping, expected: ["policy"], prefix: "notifications", layer: layer, fileURL: fileURL) {
            return .failure(issue)
        }
        guard let policyValue = mapping["policy"] as? String else {
            return .failure(diagnostic(.fieldTypeInvalid, layer: layer, fileURL: fileURL, field: "notifications.policy"))
        }
        guard let policy = AgentDefinition.Notifications.Policy(rawValue: policyValue) else {
            return .failure(
                diagnostic(.notificationPolicyInvalid, layer: layer, fileURL: fileURL, field: "notifications.policy")
            )
        }
        return .success(.init(policy: policy))
    }

    private func validateFields(
        _ mapping: [String: Any],
        expected: Set<String>,
        prefix: String,
        layer: DiscoveryLayer,
        fileURL: URL
    ) -> AgentDefinitionDiagnostic? {
        if let unknown = mapping.keys.filter({ !expected.contains($0) }).sorted().first {
            return diagnostic(.fieldUnknown, layer: layer, fileURL: fileURL, field: "\(prefix).\(unknown)")
        }
        if let missing = expected.filter({ mapping[$0] == nil }).sorted().first {
            return diagnostic(.fieldMissing, layer: layer, fileURL: fileURL, field: "\(prefix).\(missing)")
        }
        return nil
    }

    private func source(layer: DiscoveryLayer, fileURL: URL) -> AgentDefinitionSource {
        AgentDefinitionSource(kind: layer.kind, directoryName: layer.directoryName, fileURL: fileURL.standardizedFileURL)
    }

    private func diagnostic(
        _ code: AgentDefinitionDiagnostic.Code,
        layer: DiscoveryLayer,
        fileURL: URL,
        field: String? = nil
    ) -> AgentDefinitionDiagnostic {
        AgentDefinitionDiagnostic(code: code, source: source(layer: layer, fileURL: fileURL), field: field)
    }

    private static func splitDocument(
        _ document: String
    ) -> Result<(frontmatter: String, prompt: String), AgentDefinitionDiagnostic.Code> {
        let normalized = document
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        guard lines.first == "---" else { return .failure(.frontmatterMissing) }
        guard let closingIndex = lines.dropFirst().firstIndex(of: "---") else {
            return .failure(.frontmatterUnterminated)
        }
        let frontmatter = lines[1..<closingIndex].joined(separator: "\n")
        let promptStart = lines.index(after: closingIndex)
        let prompt = lines[promptStart...].joined(separator: "\n")
        return .success((frontmatter, prompt))
    }

    private static func forbiddenField(in value: Any, prefix: String = "") -> String? {
        let forbidden: Set<String> = [
            "argv", "args", "env", "environment", "binary", "executable", "command", "shell", "path",
            "working_directory", "workingDirectory",
        ]
        if let mapping = value as? [String: Any] {
            for key in mapping.keys.sorted() {
                let field = prefix.isEmpty ? key : "\(prefix).\(key)"
                if forbidden.contains(key) { return field }
                if let nested = mapping[key],
                   let result = forbiddenField(in: nested, prefix: field) {
                    return result
                }
            }
        } else if let sequence = value as? [Any] {
            for nested in sequence {
                if let result = forbiddenField(in: nested, prefix: prefix) {
                    return result
                }
            }
        }
        return nil
    }

    private static func validID(_ value: String) -> Bool {
        value.count <= 64 && value.range(
            of: #"^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$"#,
            options: .regularExpression
        ) != nil
    }

    private static func validProviderID(_ value: String) -> Bool {
        value.count <= 32 && value.range(
            of: #"^[a-z][a-z0-9]*(?:-[a-z0-9]+)*$"#,
            options: .regularExpression
        ) != nil
    }

    private static func validModelID(_ value: String) -> Bool {
        value.count <= 128 && value.range(
            of: #"^[A-Za-z0-9][A-Za-z0-9._:/-]*$"#,
            options: .regularExpression
        ) != nil
    }

    private static func validDisplayName(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return value == trimmed
            && !value.isEmpty
            && value.count <= 80
            && value.unicodeScalars.allSatisfy { !CharacterSet.controlCharacters.contains($0) }
    }
}
