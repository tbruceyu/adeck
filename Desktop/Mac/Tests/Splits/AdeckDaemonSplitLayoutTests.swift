import AppKit
import Testing
@testable import Adeck

@Suite
struct AdeckDaemonSplitLayoutTests {
    @Test func emptyLayoutHasNoRoot() {
        let tree = SplitTree<MockView>.balancedAdeckDaemonLayout(
            views: [],
            availableSize: CGSize(width: 900, height: 600)
        )

        #expect(tree.isEmpty)
    }

    @Test func layoutPreservesEveryWorkerInInputOrder() {
        let views = (0..<9).map { _ in MockView() }
        let tree = SplitTree<MockView>.balancedAdeckDaemonLayout(
            views: views,
            availableSize: CGSize(width: 1_200, height: 720)
        )

        #expect(Array(tree).map(\.id) == views.map(\.id))
        #expect(tree.zoomed == nil)
    }

    @Test func landscapeLayoutStartsWithLeftRightSplit() throws {
        let views = (0..<3).map { _ in MockView() }
        let tree = SplitTree<MockView>.balancedAdeckDaemonLayout(
            views: views,
            availableSize: CGSize(width: 1_200, height: 600)
        )

        guard case .split(let root) = tree.root else {
            Issue.record("Expected a split root")
            return
        }
        #expect(root.direction == .horizontal)
        #expect(abs(root.ratio - (2.0 / 3.0)) < 0.000_1)
    }

    @Test func portraitLayoutStartsWithTopBottomSplit() throws {
        let views = (0..<4).map { _ in MockView() }
        let tree = SplitTree<MockView>.balancedAdeckDaemonLayout(
            views: views,
            availableSize: CGSize(width: 600, height: 1_200)
        )

        guard case .split(let root) = tree.root else {
            Issue.record("Expected a split root")
            return
        }
        #expect(root.direction == .vertical)
        #expect(root.ratio == 0.5)
    }

    @Test(arguments: 1...12)
    func everySupportedPaneCountProducesTheSameLeafCount(count: Int) {
        let views = (0..<count).map { _ in MockView() }
        let tree = SplitTree<MockView>.balancedAdeckDaemonLayout(
            views: views,
            availableSize: CGSize(width: 1_440, height: 900)
        )

        #expect(Array(tree).count == count)
    }
}
