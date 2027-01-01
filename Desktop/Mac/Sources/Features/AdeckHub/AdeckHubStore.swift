#if os(macOS)
import AdeckCore
import AppKit
import Foundation
import OSLog

/// Observable controller backing the open-source macOS Adeck Hub workbench.
/// Delegates 100% of local CLI discovery, health checks, config merging,
/// whitelist storage, and snapshot rollback to `adeck-daemon` (`/v1/hub/*`).
@MainActor
final class AdeckHubStore: ObservableObject {
    static let shared = AdeckHubStore()
    private static let logger = Logger(subsystem: "dev.adeck.mac", category: "AdeckHub")

    static let primaryAgents: [(id: String, name: String)] = [
        ("claude", "Claude"),
        ("codex", "Codex"),
        ("cursor", "Cursor"),
        ("traecli", "TraeCli"),
        ("agy", "Agy"),
        ("gemini", "Gemini"),
        ("opencode", "OpenCode"),
    ]

    @Published private(set) var overview: HubOverviewDTO?
    @Published private(set) var agentHealth: [HubAgentHealthDTO] = []
    @Published private(set) var discoveredAssets: [HubDiscoveredAssetDTO] = []
    @Published private(set) var managedAssets: [HubAssetRecordDTO] = []
    @Published private(set) var snapshots: [HubSnapshotRecordDTO] = []
    @Published private(set) var transcriptPolicy: HubTranscriptPolicyDTO = .empty
    @Published var pendingApplyPlan: HubApplyPlanDTO?
    @Published var isLoading = false
    @Published var bannerMessage: String?
    @Published var errorMessage: String?

    private init() {}

    func daemonEndpoint() -> AdeckDaemonHTTPEndpoint? {
        AdeckDaemonClient.shared.activeHTTPEndpoint()
    }

    private func makeRequest(
        path: String,
        method: String = "GET",
        body: Data? = nil
    ) throws -> URLRequest {
        guard let ep = daemonEndpoint(), let baseURL = URL(string: ep.url) else {
            throw NSError(
                domain: "AdeckHub",
                code: 503,
                userInfo: [NSLocalizedDescriptionKey: "AdeckDaemon is not running"]
            )
        }
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        let url = baseURL.appendingPathComponent(trimmed)
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 20
        if !ep.token.isEmpty {
            req.setValue("Bearer \(ep.token)", forHTTPHeaderField: "Authorization")
        }
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    func refreshAll() async {
        isLoading = true
        defer { isLoading = false }
        do {
            async let ov = fetchOverview()
            async let health = fetchAgentHealth()
            async let disc = fetchDiscoveredAssets()
            async let assets = fetchManagedAssets()
            async let snaps = fetchSnapshots()
            async let wl = fetchTranscriptPolicy()

            overview = try await ov
            agentHealth = try await health
            discoveredAssets = try await disc
            managedAssets = try await assets
            snapshots = try await snaps
            transcriptPolicy = try await wl
            errorMessage = nil
        } catch {
            Self.logger.error("Failed to refresh Adeck Hub: \(error.localizedDescription, privacy: .public)")
            errorMessage = error.localizedDescription
        }
    }

    private func fetchOverview() async throws -> HubOverviewDTO {
        struct Env: Decodable { let overview: HubOverviewDTO }
        let (data, _) = try await URLSession.shared.data(for: try makeRequest(path: "/v1/hub/overview"))
        return try JSONDecoder().decode(Env.self, from: data).overview
    }

    private func fetchAgentHealth() async throws -> [HubAgentHealthDTO] {
        struct Env: Decodable { let agents: [HubAgentHealthDTO] }
        let (data, _) = try await URLSession.shared.data(for: try makeRequest(path: "/v1/hub/agents/health"))
        return try JSONDecoder().decode(Env.self, from: data).agents
    }

    private func fetchDiscoveredAssets() async throws -> [HubDiscoveredAssetDTO] {
        struct Env: Decodable { let discovered: [HubDiscoveredAssetDTO] }
        let (data, _) = try await URLSession.shared.data(for: try makeRequest(path: "/v1/hub/discover"))
        return try JSONDecoder().decode(Env.self, from: data).discovered
    }

    private func fetchManagedAssets() async throws -> [HubAssetRecordDTO] {
        struct Env: Decodable { let assets: [HubAssetRecordDTO] }
        let (data, _) = try await URLSession.shared.data(for: try makeRequest(path: "/v1/hub/assets"))
        return try JSONDecoder().decode(Env.self, from: data).assets
    }

    private func fetchSnapshots() async throws -> [HubSnapshotRecordDTO] {
        struct Env: Decodable { let snapshots: [HubSnapshotRecordDTO] }
        let (data, _) = try await URLSession.shared.data(for: try makeRequest(path: "/v1/hub/snapshots"))
        return try JSONDecoder().decode(Env.self, from: data).snapshots
    }

    private func fetchTranscriptPolicy() async throws -> HubTranscriptPolicyDTO {
        struct Env: Decodable { let policy: HubTranscriptPolicyDTO }
        let (data, _) = try await URLSession.shared.data(for: try makeRequest(path: "/v1/hub/whitelist"))
        return try JSONDecoder().decode(Env.self, from: data).policy
    }

    func repairHooks(agent: String) async {
        do {
            _ = try await URLSession.shared.data(
                for: try makeRequest(path: "/v1/hub/agents/\(agent)/repair-hooks", method: "POST", body: Data("{}".utf8))
            )
            bannerMessage = "Hooks repaired for \(agent)."
            await refreshAll()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func adoptDiscovered(
        _ item: HubDiscoveredAssetDTO,
        syncScope: String = "local_only",
        copyExternalSymlink: Bool = false
    ) async {
        do {
            let payload = try JSONSerialization.data(withJSONObject: [
                "kind": item.kind,
                "slug": item.slug,
                "path": item.path,
                "title": item.title,
                "agent": item.agent,
                "sync_scope": syncScope,
                "copy_external_symlink": copyExternalSymlink,
            ])
            _ = try await URLSession.shared.data(
                for: try makeRequest(path: "/v1/hub/adopt", method: "POST", body: payload)
            )
            bannerMessage = "Adopted \(item.title) into Adeck Hub."
            await refreshAll()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func updateAsset(_ asset: HubAssetRecordDTO) async {
        do {
            let body: [String: Any] = [
                "id": asset.id,
                "kind": asset.kind,
                "slug": asset.slug,
                "title": asset.title,
                "description": asset.description,
                "target_agents": asset.targetAgents,
                "local_enabled": asset.localEnabled,
                "sync_scope": asset.syncScope,
                "payload": [:],
            ]
            // Preserve payload via raw JSON roundtrip from current daemon list if needed;
            // daemon merges payload only when explicitly edited, so fetch raw asset first.
            let rawAssetData = try await fetchRawAssetPayload(id: asset.id)
            var mergedBody = body
            if let rawPayload = rawAssetData {
                mergedBody["payload"] = rawPayload
            }
            let payload = try JSONSerialization.data(withJSONObject: mergedBody)
            _ = try await URLSession.shared.data(
                for: try makeRequest(path: "/v1/hub/assets/\(asset.id)", method: "PUT", body: payload)
            )
            await refreshAll()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func fetchRawAssetPayload(id: String) async throws -> Any? {
        let (data, _) = try await URLSession.shared.data(for: try makeRequest(path: "/v1/hub/assets"))
        guard
            let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
            let list = root["assets"] as? [[String: Any]],
            let match = list.first(where: { ($0["id"] as? String) == id })
        else { return nil }
        return match["payload"]
    }

    func deleteAsset(id: String) async {
        do {
            _ = try await URLSession.shared.data(
                for: try makeRequest(path: "/v1/hub/assets/\(id)", method: "DELETE")
            )
            bannerMessage = "Asset removed."
            await refreshAll()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func previewApply(assetIDs: [String]? = nil, secretOverrides: [String: String] = [:]) async {
        do {
            struct Env: Decodable { let plan: HubApplyPlanDTO }
            var obj: [String: Any] = ["secret_overrides": secretOverrides]
            if let assetIDs {
                obj["asset_ids"] = assetIDs
            }
            let body = try JSONSerialization.data(withJSONObject: obj)
            let (data, _) = try await URLSession.shared.data(
                for: try makeRequest(path: "/v1/hub/apply/preview", method: "POST", body: body)
            )
            pendingApplyPlan = try JSONDecoder().decode(Env.self, from: data).plan
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func executeApply(
        reason: String = "hub_apply",
        assetIDs: [String]? = nil,
        secretOverrides: [String: String] = [:],
        repairHooks: Bool = true
    ) async {
        do {
            var obj: [String: Any] = [
                "reason": reason,
                "secret_overrides": secretOverrides,
                "repair_hooks": repairHooks,
            ]
            if let assetIDs {
                obj["asset_ids"] = assetIDs
            }
            let body = try JSONSerialization.data(withJSONObject: obj)
            _ = try await URLSession.shared.data(
                for: try makeRequest(path: "/v1/hub/restore/apply", method: "POST", body: body)
            )
            pendingApplyPlan = nil
            bannerMessage = "Changes applied with automatic pre-write backup snapshot."
            await refreshAll()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func rollbackSnapshot(id: String) async {
        do {
            _ = try await URLSession.shared.data(
                for: try makeRequest(path: "/v1/hub/snapshots/\(id)/rollback", method: "POST", body: Data("{}".utf8))
            )
            bannerMessage = "Rolled back snapshot \(id)."
            await refreshAll()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func saveTranscriptPolicy(_ policy: HubTranscriptPolicyDTO) async {
        do {
            let body = try JSONEncoder().encode(policy)
            _ = try await URLSession.shared.data(
                for: try makeRequest(path: "/v1/hub/whitelist/policy", method: "PUT", body: body)
            )
            await refreshAll()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func addWhitelistProject(path: String) async {
        do {
            let body = try JSONSerialization.data(withJSONObject: [
                "project_path": path,
                "enabled": true,
                "include_images": true,
                "include_videos": false,
                "include_files": true,
            ])
            _ = try await URLSession.shared.data(
                for: try makeRequest(path: "/v1/hub/whitelist/projects", method: "POST", body: body)
            )
            bannerMessage = "Added project to Transcript whitelist."
            await refreshAll()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func toggleWhitelistEntry(_ entry: HubTranscriptWhitelistEntryDTO) async {
        do {
            let body = try JSONSerialization.data(withJSONObject: [
                "project_path": entry.projectPath,
                "display_name": entry.displayName,
                "enabled": entry.enabled,
                "pinned": entry.pinned,
                "include_images": entry.includeImages,
                "include_videos": entry.includeVideos,
                "include_files": entry.includeFiles,
            ])
            _ = try await URLSession.shared.data(
                for: try makeRequest(path: "/v1/hub/whitelist/projects", method: "POST", body: body)
            )
            await refreshAll()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func removeWhitelistProject(id: String) async {
        do {
            _ = try await URLSession.shared.data(
                for: try makeRequest(path: "/v1/hub/whitelist/projects/\(id)", method: "DELETE")
            )
            await refreshAll()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func revealInFinder(_ path: String) {
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}
#endif
