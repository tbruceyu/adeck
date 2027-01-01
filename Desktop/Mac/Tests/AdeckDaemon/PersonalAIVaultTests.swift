import Foundation
import Testing
@testable import Adeck

@MainActor
struct PersonalAIVaultTests {
    @Test func secretRedactorStripsNestedCredentialKeys() {
        let raw = VaultJSONValue.object([
            "base_url": .string("https://example.com"),
            "bot_token": .string("live-secret-token"),
            "nested": .object([
                "api_key": .string("sk-live-123"),
                "client_secret": .string("sec-999"),
                "safe_label": .string("ok"),
            ]),
        ])

        let cleaned = VaultSecretRedactor.redact(raw)
        guard case .object(let root) = cleaned,
              case .object(let nested) = root["nested"] else {
            Issue.record("expected redacted object structure")
            return
        }
        #expect(root["base_url"] == .string("https://example.com"))
        #expect(root["bot_token"] == .string("<redacted>"))
        #expect(nested["api_key"] == .string("<redacted>"))
        #expect(nested["client_secret"] == .string("<redacted>"))
        #expect(nested["safe_label"] == .string("ok"))
    }

    @Test func offlinePersistenceAndLWWDeltaMergeWork() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("adeck-vault-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let fileURL = tmpDir.appendingPathComponent("vault-state.json")

        let service = PersonalAIVaultService(storageURL: fileURL, observeRemoteAccount: false)
        let saved = service.upsertMemory(VaultMemoryItem(
            id: "mem-1",
            layer: .preference,
            status: .proposed,
            summary: "Prefer English comments",
            content: "All code comments must be in English.",
            tags: ["coding"]
        ))
        #expect(service.proposedMemories.count == 1)

        service.approveMemory(id: saved.id)
        service.togglePinMemory(id: saved.id)
        #expect(service.proposedMemories.isEmpty)
        #expect(service.activeMemories.first?.pinned == true)

        // Reload from disk and verify persistence.
        let reloaded = PersonalAIVaultService(storageURL: fileURL, observeRemoteAccount: false)
        #expect(reloaded.activeMemories.count == 1)
        #expect(reloaded.activeMemories.first?.id == "mem-1")
        #expect(reloaded.activeMemories.first?.pinned == true)

        // Apply remote delta with a newer timestamp and verify LWW merge + search.
        reloaded.mergeRemoteDeltas(VaultDeltaChanges(
            agents: [],
            memories: [
                VaultMemoryItem(
                    id: "mem-2",
                    layer: .context,
                    status: .active,
                    summary: "每日巡检偏好",
                    content: "早九点检查测试机并推送摘要",
                    updatedAt: "2027-01-01T00:00:00Z"
                )
            ],
            configs: [],
            sessions: []
        ))
        let search = reloaded.searchLocal(query: "巡检")
        #expect(search.memories.count == 1)
        #expect(search.memories.first?.id == "mem-2")

        // Export & import portable bundle roundtrip.
        let exported = try reloaded.exportPortableBundleData()
        let freshURL = tmpDir.appendingPathComponent("fresh-vault.json")
        let fresh = PersonalAIVaultService(storageURL: freshURL, observeRemoteAccount: false)
        let importedCount = try fresh.importPortableBundleData(exported)
        #expect(importedCount >= 5)
        #expect(fresh.activeMemories.count == 2)

        // Verify upload scope strictly filters outgoing cloud sync categories.
        fresh.archiveSession(VaultInteractionSession(title: "Private Local Session"))
        fresh.uploadScope = VaultUploadScope(memories: true, agents: false, configs: false, sessions: false)
        let outgoing = fresh.buildOutgoingSyncChanges()
        #expect((outgoing["memories"] as? [[String: Any]])?.count == 2)
        #expect((outgoing["agents"] as? [[String: Any]])?.isEmpty == true)
        #expect((outgoing["configs"] as? [[String: Any]])?.isEmpty == true)
        #expect((outgoing["sessions"] as? [[String: Any]])?.isEmpty == true)
    }
}
