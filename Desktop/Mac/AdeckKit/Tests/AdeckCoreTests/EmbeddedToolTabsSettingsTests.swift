import AdeckHUD
import Foundation
import XCTest

final class EmbeddedToolTabsSettingsTests: XCTestCase {
    private func makeIsolatedDefaults() -> UserDefaults {
        let suite = "EmbeddedToolTabsSettingsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    func testDefaultsToDisabled() {
        let fresh = makeIsolatedDefaults()
        XCTAssertFalse(EmbeddedToolTabsSettings.isEnabled(defaults: fresh))
    }

    func testSetEnabledPersistsAndPostsChangeNotification() {
        let defaults = makeIsolatedDefaults()
        var notificationCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: EmbeddedToolTabsSettings.didChangeNotification,
            object: defaults,
            queue: nil
        ) { _ in
            notificationCount += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        EmbeddedToolTabsSettings.setEnabled(true, defaults: defaults)
        XCTAssertTrue(EmbeddedToolTabsSettings.isEnabled(defaults: defaults))
        XCTAssertEqual(notificationCount, 1)

        EmbeddedToolTabsSettings.setEnabled(false, defaults: defaults)
        XCTAssertFalse(EmbeddedToolTabsSettings.isEnabled(defaults: defaults))
        XCTAssertEqual(notificationCount, 2)
    }

    func testTabCloseReturnOrderDefaultsToLastVisited() {
        let fresh = makeIsolatedDefaults()
        XCTAssertEqual(TabNavigationSettings.closeReturnOrder(defaults: fresh), .lastVisited)
    }

    func testSetTabCloseReturnOrderPersistsAndPostsNotification() {
        let defaults = makeIsolatedDefaults()
        var notificationCount = 0
        let observer = NotificationCenter.default.addObserver(
            forName: TabNavigationSettings.didChangeNotification,
            object: defaults,
            queue: nil
        ) { _ in
            notificationCount += 1
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        TabNavigationSettings.setCloseReturnOrder(.natural, defaults: defaults)
        XCTAssertEqual(TabNavigationSettings.closeReturnOrder(defaults: defaults), .natural)
        XCTAssertEqual(notificationCount, 1)

        TabNavigationSettings.setCloseReturnOrder(.lastVisited, defaults: defaults)
        XCTAssertEqual(TabNavigationSettings.closeReturnOrder(defaults: defaults), .lastVisited)
        XCTAssertEqual(notificationCount, 2)
    }

    func testUnifiedSplitAndTabForwardAndBackwardCycling() {
        typealias Order = TerminalTabSplitOrder<String, String>
        let entries: [Order.Entry] = [
            .init(tabID: "termA", splits: ["A1", "A2"]),
            .init(tabID: "files", splits: []),
            .init(tabID: "gitLog", splits: []),
            .init(tabID: "termB", splits: ["B1", "B2"]),
        ]

        // Forward order: A1 -> A2 -> files -> gitLog -> B1 -> B2 -> A1
        XCTAssertEqual(
            Order.nextSlot(entries: entries, currentTab: "termA", currentSplit: "A1", direction: .next),
            .split("termA", "A2")
        )
        XCTAssertEqual(
            Order.nextSlot(entries: entries, currentTab: "termA", currentSplit: "A2", direction: .next),
            .tab("files")
        )
        XCTAssertEqual(
            Order.nextSlot(entries: entries, currentTab: "files", currentSplit: nil, direction: .next),
            .tab("gitLog")
        )
        XCTAssertEqual(
            Order.nextSlot(entries: entries, currentTab: "gitLog", currentSplit: nil, direction: .next),
            .split("termB", "B1")
        )
        XCTAssertEqual(
            Order.nextSlot(entries: entries, currentTab: "termB", currentSplit: "B1", direction: .next),
            .split("termB", "B2")
        )
        XCTAssertEqual(
            Order.nextSlot(entries: entries, currentTab: "termB", currentSplit: "B2", direction: .next),
            .split("termA", "A1")
        )

        // Backward order enters previous multi-split terminal at its LAST split
        XCTAssertEqual(
            Order.nextSlot(entries: entries, currentTab: "files", currentSplit: nil, direction: .previous),
            .split("termA", "A2")
        )
        XCTAssertEqual(
            Order.nextSlot(entries: entries, currentTab: "termA", currentSplit: "A2", direction: .previous),
            .split("termA", "A1")
        )
        XCTAssertEqual(
            Order.nextSlot(entries: entries, currentTab: "termA", currentSplit: "A1", direction: .previous),
            .split("termB", "B2")
        )

        // Single tab with single split returns nil
        XCTAssertNil(
            Order.nextSlot(entries: [.init(tabID: "solo", splits: ["S1"])], currentTab: "solo", currentSplit: "S1", direction: .next)
        )
    }
}
