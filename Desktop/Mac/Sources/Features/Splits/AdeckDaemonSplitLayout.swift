import AppKit

extension SplitTree {
    /// Builds a balanced split topology while preserving the supplied view
    /// instances and their ordering. AdeckDaemon uses this when the managed
    /// worker count changes so every live terminal remains visible.
    static func balancedAdeckDaemonLayout(
        views: [ViewType],
        availableSize: CGSize
    ) -> Self {
        guard !views.isEmpty else { return .init() }
        let size = CGSize(
            width: Swift.max(availableSize.width, 1),
            height: Swift.max(availableSize.height, 1)
        )
        return .init(
            root: balancedAdeckDaemonNode(views: ArraySlice(views), availableSize: size),
            zoomed: nil
        )
    }

    private static func balancedAdeckDaemonNode(
        views: ArraySlice<ViewType>,
        availableSize: CGSize
    ) -> Node {
        precondition(!views.isEmpty)
        guard views.count > 1 else { return .leaf(view: views[views.startIndex]) }

        let leftCount = (views.count + 1) / 2
        let splitIndex = views.index(views.startIndex, offsetBy: leftCount)
        let leftViews = views[..<splitIndex]
        let rightViews = views[splitIndex...]
        let ratio = Double(leftViews.count) / Double(views.count)
        let direction: Direction = availableSize.width >= availableSize.height
            ? .horizontal
            : .vertical

        let leftSize: CGSize
        let rightSize: CGSize
        switch direction {
        case .horizontal:
            leftSize = CGSize(
                width: availableSize.width * ratio,
                height: availableSize.height
            )
            rightSize = CGSize(
                width: availableSize.width * (1 - ratio),
                height: availableSize.height
            )
        case .vertical:
            leftSize = CGSize(
                width: availableSize.width,
                height: availableSize.height * ratio
            )
            rightSize = CGSize(
                width: availableSize.width,
                height: availableSize.height * (1 - ratio)
            )
        }

        return .split(.init(
            direction: direction,
            ratio: ratio,
            left: balancedAdeckDaemonNode(views: leftViews, availableSize: leftSize),
            right: balancedAdeckDaemonNode(views: rightViews, availableSize: rightSize)
        ))
    }
}
