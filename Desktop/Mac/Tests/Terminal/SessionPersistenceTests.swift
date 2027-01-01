import Foundation
import Testing
@testable import Adeck

@Suite
struct SessionPersistenceTests {
    @Test
    func persistedTabDecodesWithoutMaterializingSurfaces() async throws {
        let focusedID = UUID()
        let otherID = UUID()
        let data = Data("""
        {
          "focusedSurface": "\(focusedID.uuidString)",
          "effectiveFullscreenMode": "nonNative",
          "tabColor": 4,
          "titleOverride": null,
          "rightSidebarSelectedModule": "history",
          "surfaceTree": {
            "version": 1,
            "root": {
              "split": {
                "direction": { "vertical": {} },
                "ratio": 0.5,
                "left": { "view": { "uuid": "\(focusedID.uuidString)", "title": "Focused", "pwd": "/tmp" } },
                "right": { "view": { "uuid": "\(otherID.uuidString)", "title": "Other", "pwd": "/" } }
              }
            }
          },
          "futureCompatibleField": { "kept": true },
          "unrelatedRecord": { "uuid": "\(UUID().uuidString)", "title": "Not a terminal" }
        }
        """.utf8)

        let state = try JSONDecoder().decode(SessionPersistence.PersistedTabState.self, from: data)

        #expect(state.surfaceIDs == [focusedID, otherID])
        #expect(state.surfaceMetadata.map(\.title) == ["Focused", "Other"])
        #expect(state.surfaceMetadata.map(\.isFocused) == [true, false])
        #expect(state.workingDirectory == "/tmp")
        #expect(state.savedTitle == "Focused")
        #expect(state.restoredTitle(latestTitle: "👻") == "Focused")
        #expect(state.restoredTitle(latestTitle: "") == "Focused")
        #expect(state.restoredTitle(latestTitle: "Latest") == "Latest")
        #expect(state.tabColor == .red)
        #expect(state.rightSidebarSelectedModule == .history)
        #expect(state.effectiveFullscreenMode == .nonNative)
        let payload = try #require(state.deferredPayload)
        let prepared = try await Task.detached { try PreparedTerminalTabRestoration(payload: payload) }.value
        #expect(prepared.surfaces.map(\.uuidString) == [focusedID.uuidString, otherID.uuidString])
        #expect(prepared.surfaces.map(\.title) == ["Focused", "Other"])

        let merged = state.mergingMutableMetadata(
            titleOverride: "Renamed",
            tabColor: .teal,
            rightSidebarSelectedModule: .changes)
        #expect(merged.restoredTitle(latestTitle: "Stale cached title") == "Renamed")
        let roundTrip = try JSONEncoder().encode(merged)
        let json = try #require(JSONSerialization.jsonObject(with: roundTrip) as? [String: Any])
        let future = try #require(json["futureCompatibleField"] as? [String: Bool])
        #expect(future["kept"] == true)
        #expect(json["titleOverride"] as? String == "Renamed")
        #expect(json["tabColor"] as? Int == TerminalTabColor.teal.rawValue)
        #expect(json["rightSidebarSelectedModule"] as? String == SidebarModule.changes.rawValue)
    }

    @Test
    func deferredSplitMetadataUsesFocusedPaneAndStableFallback() throws {
        let leftID = UUID()
        let rightID = UUID()
        let data = Data("""
        {
          "focusedSurface": "\(rightID.uuidString.lowercased())",
          "surfaceTree": {
            "version": 1,
            "root": { "split": {
              "left": { "view": { "uuid": "\(leftID.uuidString)", "title": "Left", "pwd": "/left" } },
              "right": { "view": { "uuid": "\(rightID.uuidString)", "title": "Right", "pwd": "/right" } }
            } }
          }
        }
        """.utf8)
        let focused = try JSONDecoder().decode(SessionPersistence.PersistedTabState.self, from: data)
        #expect(focused.surfaceIDs == [leftID, rightID])
        #expect(focused.surfaceMetadata.map(\.isFocused) == [false, true])
        #expect(focused.savedTitle == "Right")
        #expect(focused.workingDirectory == "/right")

        var json = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        json["focusedSurface"] = UUID().uuidString
        let fallback = try JSONDecoder().decode(
            SessionPersistence.PersistedTabState.self,
            from: JSONSerialization.data(withJSONObject: json))
        #expect(fallback.savedTitle == "Left")
        #expect(fallback.workingDirectory == "/left")
        #expect(fallback.surfaceMetadata.map(\.isFocused) == [true, false])
    }

    @MainActor
    @Test
    func titleMetadataPersistsIndependently() throws {
        let suite = "SessionTitleMetadataStoreTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let firstID = UUID()
        let secondID = UUID()

        let store = SessionTitleMetadataStore(defaults: defaults)
        store.update(surfaceIDs: [firstID, secondID], title: "Previous title")
        store.flush()

        let restored = SessionTitleMetadataStore(defaults: defaults)
        #expect(restored.title(for: [firstID]) == "Previous title")
        #expect(restored.title(for: [secondID]) == "Previous title")
        #expect(defaults.data(forKey: SessionTitleMetadataStore.defaultsKey) != nil)
    }
}
