import AppKit

/// Managed window sizing uses display coordinates in points, never backing pixels.
enum TerminalWindowGeometry {
    static func constrained(_ frame: NSRect, to visibleFrame: NSRect) -> NSRect {
        guard visibleFrame.width > 0, visibleFrame.height > 0 else { return frame }
        var result = frame
        result.size.width = min(result.width, visibleFrame.width)
        result.size.height = min(result.height, visibleFrame.height)
        result.origin.x = max(visibleFrame.minX, min(result.minX, visibleFrame.maxX - result.width))
        result.origin.y = max(visibleFrame.minY, min(result.minY, visibleFrame.maxY - result.height))
        return result
    }

    static func isMaximized(_ frame: NSRect, on visibleFrame: NSRect) -> Bool {
        abs(frame.minX - visibleFrame.minX) <= 2 &&
            abs(frame.minY - visibleFrame.minY) <= 2 &&
            abs(frame.maxX - visibleFrame.maxX) <= 2 &&
            abs(frame.maxY - visibleFrame.maxY) <= 2
    }

    static func screenIndex(for frame: NSRect, visibleFrames: [NSRect]) -> Int? {
        var bestIndex: Int?
        var largestArea: CGFloat = 0
        for (index, visibleFrame) in visibleFrames.enumerated() {
            let overlap = frame.intersection(visibleFrame)
            guard !overlap.isEmpty, !overlap.isNull else { continue }
            let area = overlap.width * overlap.height
            if area > largestArea {
                largestArea = area
                bestIndex = index
            }
        }
        return bestIndex
    }
}
