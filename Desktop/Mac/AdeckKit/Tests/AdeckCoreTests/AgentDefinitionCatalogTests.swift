import Foundation
import XCTest
@testable import AdeckHUD

final class AgentDefinitionCatalogTests: XCTestCase {
    private var sandbox: URL!
    private var project: URL!
    private var home: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        sandbox = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        project = sandbox.appendingPathComponent("project", isDirectory: true)
        home = sandbox.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let sandbox {
            try? FileManager.default.removeItem(at: sandbox)
        }
        try super.tearDownWithError()
    }

    func testLoadsStrictV1DefinitionAndMarkdownPrompt() throws {
        try writeDefinition(
            id: "ios-worker",
            relativeDirectory: ".adeck/agents",
            document: validDocument(
                id: "ios-worker",
                name: "iOS Worker",
                role: "reviewer",
                defaultProvider: "codex",
                allowedProviders: "[codex, claude]",
                model: "openai/gpt-5-codex",
                reasoningMode: "fixed",
                effort: "high",
                executionMode: "autonomous",
                notificationPolicy: "always",
                prompt: "# Assignment\n\nReview only the assigned change."
            )
        )

        let result = load()

        XCTAssertTrue(result.diagnostics.isEmpty)
        XCTAssertEqual(result.definitions.count, 1)
        let definition = try XCTUnwrap(result.definitions.first)
        XCTAssertEqual(definition.id, "ios-worker")
        XCTAssertEqual(definition.name, "iOS Worker")
        XCTAssertEqual(definition.role, .reviewer)
        XCTAssertEqual(definition.provider.defaultID, "codex")
        XCTAssertEqual(definition.provider.allowedIDs, ["codex", "claude"])
        XCTAssertEqual(definition.model.defaultID, "openai/gpt-5-codex")
        XCTAssertEqual(definition.reasoning.mode, .fixed)
        XCTAssertEqual(definition.reasoning.effort, .high)
        XCTAssertEqual(definition.execution.mode, .autonomous)
        XCTAssertEqual(definition.notifications.policy, .always)
        XCTAssertEqual(definition.prompt, "# Assignment\n\nReview only the assigned change.")
        XCTAssertEqual(definition.source.kind, .project)
        XCTAssertEqual(definition.source.directoryName, ".adeck/agents")
    }

    func testDiscoversNativeAndCompatibilityDirectoriesAndSortsByID() throws {
        try writeDefinition(id: "z-project", relativeDirectory: ".adeck/agents")
        try writeDefinition(id: "c-claude", relativeDirectory: ".claude/agents")
        try writeDefinition(id: "b-codex", relativeDirectory: ".codex/agents")
        try writeDefinition(id: "d-opencode", relativeDirectory: ".opencode/agents")
        try writeDefinition(id: "a-global", relativeDirectory: ".adeck/agents", base: home)
        try writeDefinition(id: "e-global-claude", relativeDirectory: ".claude/agents", base: home)
        try writeDefinition(id: "f-global-opencode", relativeDirectory: ".config/opencode/agents", base: home)

        let result = load()

        XCTAssertTrue(result.diagnostics.isEmpty)
        XCTAssertEqual(
            result.definitions.map(\.id),
            ["a-global", "b-codex", "c-claude", "d-opencode", "e-global-claude", "f-global-opencode", "z-project"]
        )
        XCTAssertEqual(result.definitions.first(where: { $0.id == "c-claude" })?.source.kind, .projectCompatibility)
        XCTAssertEqual(result.definitions.first(where: { $0.id == "a-global" })?.source.kind, .global)
        XCTAssertEqual(result.definitions.first(where: { $0.id == "e-global-claude" })?.source.kind, .globalCompatibility)
    }

    func testHigherPrecedenceUsesWholeDocumentWithoutMerging() throws {
        try writeDefinition(
            id: "worker",
            relativeDirectory: ".adeck/agents",
            document: validDocument(id: "worker", name: "Project Definition", model: "project-model", prompt: "Project prompt")
        )
        try writeDefinition(
            id: "worker",
            relativeDirectory: ".claude/agents",
            document: validDocument(id: "worker", name: "Compatibility Definition", model: "compat-model", prompt: "Compatibility prompt")
        )
        try writeDefinition(
            id: "worker",
            relativeDirectory: ".adeck/agents",
            base: home,
            document: validDocument(id: "worker", name: "Global Definition", model: "global-model", prompt: "Global prompt")
        )

        let result = load()

        XCTAssertEqual(result.definitions.count, 1)
        XCTAssertEqual(result.definitions[0].name, "Project Definition")
        XCTAssertEqual(result.definitions[0].model.defaultID, "project-model")
        XCTAssertEqual(result.definitions[0].prompt, "Project prompt")
        XCTAssertEqual(result.diagnostics.map(\.code), [.shadowedByHigherPrecedence, .shadowedByHigherPrecedence])
    }

    func testInvalidHigherPrecedenceDefinitionBlocksValidLowerDefinition() throws {
        let invalid = validDocument(id: "worker").replacingOccurrences(of: "schema: adeck.dev/agent/v1", with: "schema: adeck.dev/agent/v2")
        try writeDefinition(id: "worker", relativeDirectory: ".adeck/agents", document: invalid)
        try writeDefinition(id: "worker", relativeDirectory: ".adeck/agents", base: home)

        let result = load()

        XCTAssertTrue(result.definitions.isEmpty)
        XCTAssertEqual(result.diagnostics.map(\.code), [.schemaUnsupported, .blockedByInvalidHigherPrecedence])
        XCTAssertEqual(result.diagnostics[1].source.kind, .global)
    }

    func testInvalidProjectCompatibilityDefinitionBlocksGlobalNativeDefinition() throws {
        let invalid = validDocument(id: "worker").replacingOccurrences(of: "mode: managed", with: "mode: shell")
        try writeDefinition(id: "worker", relativeDirectory: ".claude/agents", document: invalid)
        try writeDefinition(id: "worker", relativeDirectory: ".adeck/agents", base: home)

        let result = load()

        XCTAssertTrue(result.definitions.isEmpty)
        XCTAssertEqual(result.diagnostics.map(\.code), [.executionModeInvalid, .blockedByInvalidHigherPrecedence])
    }

    func testRejectsExecutableArgvAndEnvironmentFieldsAtAnySchemaDepth() throws {
        let documents = [
            "argv": addingTopLevel("argv: [--dangerous]", to: validDocument(id: "argv")),
            "binary": addingTopLevel("binary: /tmp/agent", to: validDocument(id: "binary")),
            "env": addingNested("  env: {TOKEN: secret}", after: "execution:", in: validDocument(id: "env")),
            "command": addingNested("  command: rm", after: "provider:", in: validDocument(id: "command")),
        ]
        for (id, document) in documents {
            try writeDefinition(id: id, relativeDirectory: ".adeck/agents", document: document)
        }

        let result = load()

        XCTAssertTrue(result.definitions.isEmpty)
        XCTAssertEqual(result.diagnostics.count, documents.count)
        XCTAssertTrue(result.diagnostics.allSatisfy { $0.code == .forbiddenExecutionField })
        XCTAssertEqual(Set(result.diagnostics.compactMap(\.field)), ["argv", "binary", "execution.env", "provider.command"])
    }

    func testRejectsUnknownAndMissingFieldsInsteadOfApplyingDefaults() throws {
        let unknown = addingTopLevel("description: Must not be accepted", to: validDocument(id: "unknown"))
        let missing = validDocument(id: "missing").replacingOccurrences(of: "name: Test Agent\n", with: "")
        let duplicate = validDocument(id: "duplicate").replacingOccurrences(
            of: "  default: claude\n",
            with: "  default: claude\n  default: codex\n"
        )
        try writeDefinition(id: "unknown", relativeDirectory: ".adeck/agents", document: unknown)
        try writeDefinition(id: "missing", relativeDirectory: ".adeck/agents", document: missing)
        try writeDefinition(id: "duplicate", relativeDirectory: ".adeck/agents", document: duplicate)

        let result = load()
        let byFile = Dictionary(uniqueKeysWithValues: result.diagnostics.map { ($0.source.fileURL.lastPathComponent, $0) })

        XCTAssertEqual(byFile["unknown.md"]?.code, .fieldUnknown)
        XCTAssertEqual(byFile["unknown.md"]?.field, "description")
        XCTAssertEqual(byFile["missing.md"]?.code, .fieldMissing)
        XCTAssertEqual(byFile["missing.md"]?.field, "name")
        XCTAssertEqual(byFile["duplicate.md"]?.code, .yamlInvalid)
        XCTAssertNil(byFile["duplicate.md"]?.field)
    }

    func testValidatesFilenameIDSchemaRoleNameAndPrompt() throws {
        try writeDefinition(id: "wrong-file", relativeDirectory: ".adeck/agents", document: validDocument(id: "different-id"))
        try writeDefinition(id: "Bad_ID", relativeDirectory: ".adeck/agents", document: validDocument(id: "Bad_ID"))
        try writeDefinition(id: "bad-role", relativeDirectory: ".adeck/agents", document: validDocument(id: "bad-role", role: "shell"))
        try writeDefinition(id: "bad-name", relativeDirectory: ".adeck/agents", document: validDocument(id: "bad-name", name: "\"  Padded  \""))
        try writeDefinition(id: "empty-prompt", relativeDirectory: ".adeck/agents", document: validDocument(id: "empty-prompt", prompt: " \n"))

        let result = load()
        let byFile = Dictionary(uniqueKeysWithValues: result.diagnostics.map { ($0.source.fileURL.lastPathComponent, $0.code) })

        XCTAssertEqual(byFile["wrong-file.md"], .filenameIDMismatch)
        XCTAssertEqual(byFile["Bad_ID.md"], .filenameInvalid)
        XCTAssertEqual(byFile["bad-role.md"], .roleInvalid)
        XCTAssertEqual(byFile["bad-name.md"], .nameInvalid)
        XCTAssertEqual(byFile["empty-prompt.md"], .promptEmpty)
    }

    func testValidatesProviderAndModelWithoutShellLikeValues() throws {
        let cases: [(String, String, AgentDefinitionDiagnostic.Code)] = [
            ("provider-format", validDocument(id: "provider-format", defaultProvider: "codex;rm", allowedProviders: "[codex;rm]"), .providerInvalid),
            ("provider-duplicate", validDocument(id: "provider-duplicate", allowedProviders: "[claude, claude]"), .providerDuplicate),
            ("provider-default", validDocument(id: "provider-default", defaultProvider: "codex", allowedProviders: "[claude]"), .providerDefaultNotAllowed),
            ("model-format", validDocument(id: "model-format", model: "gpt-5; rm"), .modelInvalid),
        ]
        for (id, document, _) in cases {
            try writeDefinition(id: id, relativeDirectory: ".adeck/agents", document: document)
        }

        let result = load()
        let byFile = Dictionary(uniqueKeysWithValues: result.diagnostics.map { ($0.source.fileURL.deletingPathExtension().lastPathComponent, $0.code) })
        for (id, _, expected) in cases {
            XCTAssertEqual(byFile[id], expected, id)
        }
    }

    func testValidatesReasoningExecutionAndNotificationEnums() throws {
        let cases: [(String, String, AgentDefinitionDiagnostic.Code)] = [
            ("reasoning-mode", validDocument(id: "reasoning-mode", reasoningMode: "automatic"), .reasoningModeInvalid),
            ("reasoning-effort", validDocument(id: "reasoning-effort", effort: "extreme"), .reasoningEffortInvalid),
            ("execution", validDocument(id: "execution", executionMode: "terminal"), .executionModeInvalid),
            ("notification", validDocument(id: "notification", notificationPolicy: "on-failure"), .notificationPolicyInvalid),
            (
                "codex-effort",
                validDocument(
                    id: "codex-effort",
                    defaultProvider: "codex",
                    allowedProviders: "[codex]",
                    model: "gpt-5-codex",
                    effort: "xhigh"
                ),
                .reasoningEffortUnsupported
            ),
        ]
        for (id, document, _) in cases {
            try writeDefinition(id: id, relativeDirectory: ".adeck/agents", document: document)
        }

        let result = load()
        let byFile = Dictionary(uniqueKeysWithValues: result.diagnostics.map { ($0.source.fileURL.deletingPathExtension().lastPathComponent, $0.code) })
        for (id, _, expected) in cases {
            XCTAssertEqual(byFile[id], expected, id)
        }
    }

    func testReportsFrontmatterYAMLAndTypeFailuresWithStableCodes() throws {
        try writeDefinition(id: "missing-frontmatter", relativeDirectory: ".adeck/agents", document: "Prompt only")
        try writeDefinition(id: "unterminated", relativeDirectory: ".adeck/agents", document: "---\nschema: adeck.dev/agent/v1\nNo closing marker")
        try writeDefinition(id: "yaml", relativeDirectory: ".adeck/agents", document: "---\n[broken\n---\nPrompt")
        try writeDefinition(id: "mapping", relativeDirectory: ".adeck/agents", document: "---\n- item\n---\nPrompt")
        let wrongType = validDocument(id: "wrong-type").replacingOccurrences(of: "allowed: [claude]", with: "allowed: claude")
        try writeDefinition(id: "wrong-type", relativeDirectory: ".adeck/agents", document: wrongType)

        let result = load()
        let byFile = Dictionary(uniqueKeysWithValues: result.diagnostics.map { ($0.source.fileURL.deletingPathExtension().lastPathComponent, $0.code) })

        XCTAssertEqual(byFile["missing-frontmatter"], .frontmatterMissing)
        XCTAssertEqual(byFile["unterminated"], .frontmatterUnterminated)
        XCTAssertEqual(byFile["yaml"], .yamlInvalid)
        XCTAssertEqual(byFile["mapping"], .frontmatterNotMapping)
        XCTAssertEqual(byFile["wrong-type"], .fieldTypeInvalid)
    }

    func testRejectsOversizedNonUTF8AndSymbolicLinkFiles() throws {
        let directory = project.appendingPathComponent(".adeck/agents", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let oversized = directory.appendingPathComponent("oversized.md")
        try Data(repeating: 65, count: AgentDefinitionCatalog.maximumFileSize + 1).write(to: oversized)
        try Data([0xFF, 0xFE, 0xFD]).write(to: directory.appendingPathComponent("invalid-utf8.md"))

        let target = sandbox.appendingPathComponent("target.md")
        try validDocument(id: "linked").write(to: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(
            at: directory.appendingPathComponent("linked.md"),
            withDestinationURL: target
        )

        let result = load()
        let byFile = Dictionary(uniqueKeysWithValues: result.diagnostics.map { ($0.source.fileURL.lastPathComponent, $0.code) })

        XCTAssertEqual(byFile["oversized.md"], .fileTooLarge)
        XCTAssertEqual(byFile["invalid-utf8.md"], .invalidUTF8)
        XCTAssertEqual(byFile["linked.md"], .fileNotRegular)
    }

    func testOrderingIsStableAndNonMarkdownFilesAreIgnored() throws {
        for id in ["zeta", "alpha", "middle"] {
            try writeDefinition(id: id, relativeDirectory: ".adeck/agents")
        }
        let ignored = project.appendingPathComponent(".adeck/agents/ignored.yaml")
        try "not an agent".write(to: ignored, atomically: true, encoding: .utf8)

        let first = load()
        let second = load()

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.definitions.map(\.id), ["alpha", "middle", "zeta"])
        XCTAssertTrue(first.diagnostics.isEmpty)
    }

    private func load() -> AgentDefinitionCatalogResult {
        AgentDefinitionCatalog(projectDirectory: project, homeDirectory: home).load()
    }

    private func writeDefinition(
        id: String,
        relativeDirectory: String,
        base: URL? = nil,
        document: String? = nil
    ) throws {
        let directory = (base ?? project).appendingPathComponent(relativeDirectory, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try (document ?? validDocument(id: id)).write(
            to: directory.appendingPathComponent("\(id).md"),
            atomically: true,
            encoding: .utf8
        )
    }

    private func validDocument(
        id: String,
        name: String = "Test Agent",
        role: String = "worker",
        defaultProvider: String = "claude",
        allowedProviders: String = "[claude]",
        model: String = "claude-sonnet-4-5",
        reasoningMode: String = "adaptive",
        effort: String = "medium",
        executionMode: String = "managed",
        notificationPolicy: String = "inherit",
        prompt: String = "Complete the assigned task."
    ) -> String {
        """
        ---
        schema: adeck.dev/agent/v1
        id: \(id)
        name: \(name)
        role: \(role)
        provider:
          default: \(defaultProvider)
          allowed: \(allowedProviders)
        model:
          default: \(model)
        reasoning:
          mode: \(reasoningMode)
          effort: \(effort)
        execution:
          mode: \(executionMode)
        notifications:
          policy: \(notificationPolicy)
        ---

        \(prompt)
        """
    }

    private func addingTopLevel(_ line: String, to document: String) -> String {
        document.replacingOccurrences(of: "role: worker\n", with: "role: worker\n\(line)\n")
    }

    private func addingNested(_ line: String, after anchor: String, in document: String) -> String {
        document.replacingOccurrences(of: "\(anchor)\n", with: "\(anchor)\n\(line)\n")
    }
}
