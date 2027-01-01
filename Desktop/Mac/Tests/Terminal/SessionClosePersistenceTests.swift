import AppKit
import Foundation
import Testing
@testable import Adeck

@Suite(.serialized)
@MainActor
struct SessionClosePersistenceTests {
    @Test func closedTabIsRemovedBeforeTheNextMainLoopTurn() throws {
        resetPersistence()
        let controllers = try makePendingTabs(count: 3)
        defer { cleanup(controllers) }
        SessionPersistence.save(windowSaveState: "always")
        let originalIDs = try snapshotSurfaceIDs()
        #expect(originalIDs.count == 3)
        let closedID = try #require(controllers[1].deferredSurfaceMetadata.first?.id)

        controllers[1].close()

        // There is deliberately no await or runloop spin before checking disk.
        #expect(try snapshotSurfaceIDs() == originalIDs.subtracting([closedID]))
        #expect(controllers[1].isClosingWindow)
    }

    @Test func closingAllTabsIndividuallyPreservesTheFinalTabSnapshot() throws {
        resetPersistence()
        let controllers = try makePendingTabs(count: 3)
        defer { cleanup(controllers) }
        SessionPersistence.save(windowSaveState: "always")
        #expect(FileManager.default.fileExists(atPath: snapshotURL.path))
        let lastID = try #require(controllers.last?.deferredSurfaceMetadata.first?.id)

        controllers.forEach { $0.close() }

        #expect(FileManager.default.fileExists(atPath: snapshotURL.path))
        #expect(try snapshotSurfaceIDs() == [lastID])
        #expect(controllers.allSatisfy { $0.isClosingWindow })
        #expect(controllers.allSatisfy { !$0.hasPersistableSession })
    }

    @Test func closingLastMultiTabWindowPreservesAllTabs() throws {
        resetPersistence()
        let controllers = try makePendingTabs(count: 3)
        defer { cleanup(controllers) }
        SessionPersistence.save(windowSaveState: "always")
        let originalIDs = try snapshotSurfaceIDs()
        #expect(originalIDs.count == 3)

        controllers[0].closeWindowImmediately()

        #expect(FileManager.default.fileExists(atPath: snapshotURL.path))
        #expect(try snapshotSurfaceIDs() == originalIDs)
        #expect(controllers.allSatisfy { $0.isClosingWindow })
    }

    @Test func closingOneOfTwoWindowsPersistsOnlyTheRemainingWindow() throws {
        resetPersistence()
        let firstWindowTabs = try makePendingTabs(count: 2)
        let secondWindowTabs = try makePendingTabs(count: 2)
        defer {
            cleanup(firstWindowTabs)
            cleanup(secondWindowTabs)
        }
        SessionPersistence.save(windowSaveState: "always")
        let secondWindowIDs = Set(secondWindowTabs.compactMap { $0.deferredSurfaceMetadata.first?.id })
        #expect(secondWindowIDs.count == 2)

        firstWindowTabs[0].closeWindowImmediately()

        #expect(try snapshotSurfaceIDs() == secondWindowIDs)
    }

    @Test func neverSaveStateStillClearsSnapshot() throws {
        resetPersistence()
        let controllers = try makePendingTabs(count: 2)
        defer { cleanup(controllers) }
        SessionPersistence.save(windowSaveState: "always")
        #expect(FileManager.default.fileExists(atPath: snapshotURL.path))

        SessionPersistence.save(windowSaveState: "never")

        #expect(!FileManager.default.fileExists(atPath: snapshotURL.path))
    }

    @Test func queuedAutosaveCannotResurrectClosedTabs() throws {
        resetPersistence()
        let controllers = try makePendingTabs(count: 2)
        defer { cleanup(controllers) }
        let keptID = try #require(controllers[1].deferredSurfaceMetadata.first?.id)
        SessionPersistence.save(windowSaveState: "always")
        SessionPersistence.save(windowSaveState: "always", isAutosave: true)

        controllers.forEach { $0.close() }

        // Draining the serial writer ensures the earlier two-tab autosave cannot
        // overwrite the post-close single-tab snapshot.
        #expect(try snapshotSurfaceIDs() == [keptID])
    }

    @Test func appTerminationTeardownDoesNotEraseItsFinalOpenSession() throws {
        resetPersistence()
        let controllers = try makePendingTabs(count: 2)
        defer { cleanup(controllers) }
        SessionPersistence.beginTermination()
        SessionPersistence.save(windowSaveState: "always")
        let finalIDs = try snapshotSurfaceIDs()
        #expect(finalIDs.count == 2)

        controllers.forEach { $0.close() }

        #expect(try snapshotSurfaceIDs() == finalIDs)
    }

    @Test func closingControllerIsExcludedBeforeItsContentIsRemoved() throws {
        resetPersistence()
        let controllers = try makePendingTabs(count: 2)
        defer { cleanup(controllers) }
        let closedID = try #require(controllers[1].deferredSurfaceMetadata.first?.id)
        let keptID = try #require(controllers[0].deferredSurfaceMetadata.first?.id)
        controllers[1].prepareForWindowClose()
        #expect(controllers[1].window?.contentView != nil)
        #expect(controllers[1].hasPersistableSession)

        SessionPersistence.save(windowSaveState: "always")

        let savedIDs = try snapshotSurfaceIDs()
        #expect(savedIDs == [keptID])
        #expect(!savedIDs.contains(closedID))
    }

    private func makePendingTabs(count: Int) throws -> [TerminalController] {
        let delegate = try #require(NSApp.delegate as? AppDelegate)
        #expect(delegate.ghostty.config.sessionRestore)
        #expect(delegate.ghostty.config.windowSaveState != "never")
        let controllers = try (0..<count).map { index in
            let controller = TerminalController(delegate.ghostty, withSurfaceTree: .init())
            let id = UUID()
            let state = try JSONDecoder().decode(SessionPersistence.PersistedTabState.self, from: Data("""
            {
              "focusedSurface": "\(id.uuidString)",
              "surfaceTree": {
                "version": 1,
                "root": { "view": { "uuid": "\(id.uuidString)", "pwd": "/tmp", "title": "Saved tab \(index)" } }
              }
            }
            """.utf8))
            controller.configurePendingRestoration(state, cachedTitle: "Saved tab \(index)")
            return controller
        }
        let firstWindow = try #require(controllers.first?.window)
        let previousTabbingMode = firstWindow.tabbingMode
        firstWindow.tabbingMode = .disallowed
        firstWindow.makeKeyAndOrderFront(nil)
        firstWindow.tabbingMode = previousTabbingMode
        for controller in controllers.dropFirst() {
            let window = try #require(controller.window)
            #expect(firstWindow.addTabbedWindowSafely(window, ordered: .above))
        }
        firstWindow.makeKeyAndOrderFront(nil)
        return controllers
    }

    private var snapshotURL: URL {
        SessionPersistence.fileURL
    }

    private func snapshotSurfaceIDs() throws -> Set<UUID> {
        let data = try Data(contentsOf: snapshotURL)
        let root = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let windows = try #require(root["windows"] as? [[String: Any]])
        var ids = Set<UUID>()
        for window in windows {
            for tab in window["tabs"] as? [[String: Any]] ?? [] {
                let tree = tab["surfaceTree"] as? [String: Any]
                let node = tree?["root"] as? [String: Any]
                let view = node?["view"] as? [String: Any]
                if let text = view?["uuid"] as? String, let id = UUID(uuidString: text) {
                    ids.insert(id)
                }
            }
        }
        return ids
    }

    private func resetPersistence() {
        SessionPersistence.startAutosave { "always" }
        SessionPersistence.stopAutosave()
        SessionPersistence.clear()
    }

    private func cleanup(_ controllers: [TerminalController]) {
        controllers.forEach { $0.close() }
        resetPersistence()
    }
}
