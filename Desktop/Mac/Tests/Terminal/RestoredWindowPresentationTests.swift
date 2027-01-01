import AppKit
import CoreGraphics
import Combine
import Foundation
import Testing
@testable import Adeck

/// Presentation assertions must inspect WindowServer, not just NSWindow.isVisible.
@Suite(.serialized)
@MainActor
struct RestoredWindowPresentationTests {
    @Test(arguments: [0, 1, 2])
    func selectedRestoredTabIsActuallyOnScreen(selectedIndex: Int) async throws {
        let app = try #require(NSApp.delegate as? AppDelegate)
        let originalWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer {
            for window in NSApp.windows where !originalWindows.contains(ObjectIdentifier(window)) {
                if window.windowController is TerminalController { window.close() }
            }
            SessionPersistence.stopAutosave()
        }
        let titles = (0..<3).map { "Presentation \(UUID().uuidString) tab \($0)" }
        let data = try sessionData(titles: titles, selectedIndex: selectedIndex)
        #expect(SessionPersistence.restore(app.ghostty, from: data))

        // Allow pending view attachment and native window transactions to settle.
        // This is a bounded test wait, not a production timer/retry for presentation.
        try await Task.sleep(for: .milliseconds(150))
        let selected = try #require(NSApp.windows.first { $0.title == titles[selectedIndex] })
        let group = try #require(selected.tabGroup)
        #expect(group.windows.count == 3)
        #expect(group.selectedWindow === selected)
        #expect(selected.isVisible)
        let numbers = onScreenWindowNumbers()
        #expect(numbers.contains(selected.windowNumber))
        #expect(group.windows.filter { numbers.contains($0.windowNumber) }.count == 1)
        for (index, title) in titles.enumerated() {
            let window = try #require(NSApp.windows.first { $0.title == title })
            let controller = try #require(window.windowController as? TerminalController)
            if index == selectedIndex {
                try await waitForMaterialization(controller)
                #expect(!controller.surfaceTree.isEmpty)
            } else {
                #expect(controller.surfaceTree.isEmpty)
                #expect(controller.hasDeferredSurfaces)
            }
        }
    }

    @Test func tabNavigationAfterRestorationKeepsTheSelectedWindowOnScreen() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate)
        let originalWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        defer {
            for window in NSApp.windows where !originalWindows.contains(ObjectIdentifier(window)) {
                if window.windowController is TerminalController { window.close() }
            }
            SessionPersistence.stopAutosave()
        }
        let titles = (0..<2).map { "Dock presentation \(UUID().uuidString) tab \($0)" }
        #expect(SessionPersistence.restore(app.ghostty, from: try sessionData(titles: titles, selectedIndex: 1)))
        try await Task.sleep(for: .milliseconds(150))
        let second = try #require(NSApp.windows.first { $0.title == titles[1] })
        let controller = try #require(second.windowController as? TerminalController)
        let model = try #require(controller.tabsModel)
        for index in [0, 1, 0, 1] {
            model.rebuild()
            let tab = try #require(model.tabs.first { $0.title == titles[index] })
            model.select(tab)
            try await Task.sleep(for: .milliseconds(100))
            #expect(second.tabGroup?.selectedWindow === tab.window)
            #expect(onScreenWindowNumbers().contains(tab.window.windowNumber))
            #expect(tab.window.contentView is TerminalViewContainer)
        }
    }

    @Test func quittingBeforeDeferredAssemblyPreservesTheSnapshot() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate)
        let originalWindows = Set(NSApp.windows.map(ObjectIdentifier.init))
        let data = try sessionData(titles: ["Pending quit \(UUID().uuidString)"], selectedIndex: 0)
        let file = SessionPersistence.fileURL
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        defer {
            SessionPersistence.startAutosave { "always" }
            SessionPersistence.stopAutosave()
        }
        #expect(SessionPersistence.restore(app.ghostty, from: data))
        SessionPersistence.beginTermination()
        SessionPersistence.save(windowSaveState: "always")
        #expect(try Data(contentsOf: file) == data)
        try await Task.sleep(for: .milliseconds(150))
        #expect(!NSApp.windows.contains {
            $0.windowController is TerminalController && !originalWindows.contains(ObjectIdentifier($0))
        })
    }

    @Test func presentPreferredTerminalRestoresPersistedSessionFromBackgroundLoginMode() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate)
        for controller in TerminalController.all {
            controller.window?.close()
        }
        SessionPersistence.stopAutosave()
        let titles = (0..<2).map { "StatusBar wake \(UUID().uuidString) tab \($0)" }
        let data = try sessionData(titles: titles, selectedIndex: 1)
        let file = SessionPersistence.fileURL
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        defer {
            app.setBackgroundOnlyLoginSessionForTesting(false)
            for controller in TerminalController.all {
                controller.window?.close()
            }
            SessionPersistence.stopAutosave()
            SessionPersistence.clear()
        }

        app.setBackgroundOnlyLoginSessionForTesting(true)
        NotificationCenter.default.post(
            name: Notification.Name("dev.adeck.mac.presentPreferredTerminal"),
            object: nil
        )
        #expect(!app.isBackgroundOnlyLoginSession)
        #expect(SessionPersistence.hasPendingRestore)

        // Repeated clicks while restoration is queued must not spawn a blank window.
        app.presentPreferredTerminal()
        #expect(TerminalController.all.isEmpty)

        // Autosave/save arriving before deferred assembly completes must keep disk intact.
        SessionPersistence.save(windowSaveState: "always")
        #expect(try Data(contentsOf: file) == data)

        try await Task.sleep(for: .milliseconds(200))
        #expect(TerminalController.all.count == 2)
        for title in titles {
            #expect(NSApp.windows.contains { $0.title == title })
        }
    }

    @Test func newWindowInBackgroundLoginModeRestoresPersistedSessionFirst() async throws {
        let app = try #require(NSApp.delegate as? AppDelegate)
        for controller in TerminalController.all {
            controller.window?.close()
        }
        SessionPersistence.stopAutosave()
        let titles = (0..<2).map { "Login newWindow \(UUID().uuidString) tab \($0)" }
        let data = try sessionData(titles: titles, selectedIndex: 0)
        let file = SessionPersistence.fileURL
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        defer {
            app.setBackgroundOnlyLoginSessionForTesting(false)
            for controller in TerminalController.all {
                controller.window?.close()
            }
            SessionPersistence.stopAutosave()
            SessionPersistence.clear()
        }

        app.setBackgroundOnlyLoginSessionForTesting(true)
        NotificationCenter.default.post(
            name: Ghostty.Notification.ghosttyNewWindow,
            object: nil
        )
        #expect(!app.isBackgroundOnlyLoginSession)
        #expect(SessionPersistence.hasPendingRestore)

        try await Task.sleep(for: .milliseconds(200))
        #expect(TerminalController.all.count == 2)
        for title in titles {
            #expect(NSApp.windows.contains { $0.title == title })
        }
    }

    private enum MaterializationTimeout: Error { case expired }

    private func waitForMaterialization(_ controller: TerminalController) async throws {
        guard controller.surfaceTree.isEmpty else { return }
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor in
                for await tree in controller.$surfaceTree.values where !tree.isEmpty { return }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(2))
                throw MaterializationTimeout.expired
            }
            _ = try await group.next()
            group.cancelAll()
        }
    }

    private func onScreenWindowNumbers() -> Set<Int> {
        guard let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
            as? [[String: Any]] else { return [] }
        return Set(windows.compactMap { $0[kCGWindowNumber as String] as? Int })
    }

    private func sessionData(titles: [String], selectedIndex: Int) throws -> Data {
        let tabs: [[String: Any]] = titles.map { title in
            let id = UUID().uuidString
            return [
                "focusedSurface": id, "titleOverride": title,
                "effectiveFullscreenMode": "native",
                "surfaceTree": ["version": 1, "root": ["view": [
                    "uuid": id, "pwd": "/tmp", "title": title, "scrollback": "Saved output\n"
                ]]]
            ]
        }
        return try JSONSerialization.data(withJSONObject: [
            "version": 1, "windows": [[
                "tabs": tabs, "focusedTabIndex": selectedIndex,
                "frame": ["x": 200, "y": 200, "width": 900, "height": 650]
            ]]
        ])
    }
}
