import AppKit
import ApplicationServices

struct QPWindowCommand: Identifiable, Hashable, Sendable {
    enum ID: String, CaseIterable, Sendable {
        case leftHalf, rightHalf, topHalf, bottomHalf
        case topLeftQuarter, topRightQuarter, bottomLeftQuarter, bottomRightQuarter
        case firstThird, centerThird, lastThird
        case firstTwoThirds, lastTwoThirds
        case maximize, almostMaximize, center, centerHalf
        case maximizeHeight, maximizeWidth
        case makeLarger, makeSmaller, restore
        case nextDisplay, previousDisplay
        case toggleFullscreen
        case previousSpace, nextSpace
    }

    let id: ID
    var entryID: String { "qp-win:\(id.rawValue)" }

    var title: String {
        switch id {
        case .leftHalf: return String(localized: "Left Half")
        case .rightHalf: return String(localized: "Right Half")
        case .topHalf: return String(localized: "Top Half")
        case .bottomHalf: return String(localized: "Bottom Half")
        case .topLeftQuarter: return String(localized: "Top Left Quarter")
        case .topRightQuarter: return String(localized: "Top Right Quarter")
        case .bottomLeftQuarter: return String(localized: "Bottom Left Quarter")
        case .bottomRightQuarter: return String(localized: "Bottom Right Quarter")
        case .firstThird: return String(localized: "First Third")
        case .centerThird: return String(localized: "Center Third")
        case .lastThird: return String(localized: "Last Third")
        case .firstTwoThirds: return String(localized: "First Two Thirds")
        case .lastTwoThirds: return String(localized: "Last Two Thirds")
        case .maximize: return String(localized: "Maximize")
        case .almostMaximize: return String(localized: "Almost Maximize")
        case .center: return String(localized: "Center Window")
        case .centerHalf: return String(localized: "Center Half")
        case .maximizeHeight: return String(localized: "Maximize Height")
        case .maximizeWidth: return String(localized: "Maximize Width")
        case .makeLarger: return String(localized: "Make Larger")
        case .makeSmaller: return String(localized: "Make Smaller")
        case .restore: return String(localized: "Restore Window")
        case .nextDisplay: return String(localized: "Next Display")
        case .previousDisplay: return String(localized: "Previous Display")
        case .toggleFullscreen: return String(localized: "Toggle Fullscreen")
        case .previousSpace: return String(localized: "Previous Space")
        case .nextSpace: return String(localized: "Next Space")
        }
    }

    var aliases: [String] {
        switch id {
        case .leftHalf: return ["left", "left half", "左半屏", "左分屏", "分屏"]
        case .rightHalf: return ["right", "right half", "右半屏", "右分屏", "分屏"]
        case .topHalf: return ["top", "top half", "上半屏", "上分屏", "分屏"]
        case .bottomHalf: return ["bottom", "bottom half", "下半屏", "下分屏", "分屏"]
        case .topLeftQuarter: return ["top left", "左上四分之一", "左上角", "分屏"]
        case .topRightQuarter: return ["top right", "右上四分之一", "右上角", "分屏"]
        case .bottomLeftQuarter: return ["bottom left", "左下四分之一", "左下角", "分屏"]
        case .bottomRightQuarter: return ["bottom right", "右下四分之一", "右下角", "分屏"]
        case .firstThird: return ["first third", "左三分之一", "分屏"]
        case .centerThird: return ["center third", "中三分之一", "分屏"]
        case .lastThird: return ["last third", "右三分之一", "分屏"]
        case .firstTwoThirds: return ["first two thirds", "左三分之二", "分屏"]
        case .lastTwoThirds: return ["last two thirds", "右三分之二", "分屏"]
        case .maximize: return ["maximize", "max", "最大化", "全屏铺满"]
        case .almostMaximize: return ["almost maximize", "几乎最大化"]
        case .center: return ["center", "center window", "居中", "窗口居中"]
        case .centerHalf: return ["center half", "居中半屏"]
        case .maximizeHeight: return ["maximize height", "最大高度", "纵向铺满"]
        case .maximizeWidth: return ["maximize width", "最大宽度", "横向铺满"]
        case .makeLarger: return ["larger", "bigger", "放大窗口", "变大"]
        case .makeSmaller: return ["smaller", "shrink", "缩小窗口", "变小"]
        case .restore: return ["restore", "undo window", "还原窗口", "恢复窗口"]
        case .nextDisplay: return ["next display", "next monitor", "下一个显示器", "切屏"]
        case .previousDisplay: return ["previous display", "prev monitor", "上一个显示器", "切屏"]
        case .toggleFullscreen: return ["fullscreen", "toggle fullscreen", "全屏", "切换全屏"]
        case .previousSpace: return ["previous space", "prev desktop", "上一个桌面", "空间"]
        case .nextSpace: return ["next space", "next desktop", "下一个桌面", "空间"]
        }
    }

    var systemImage: String { "macwindow" }

    func asItem(relevanceScore: Int? = nil) -> ALItem {
        ALItem(
            id: entryID,
            kind: .windowCommand,
            title: title,
            subtitle: String(localized: "Window"),
            systemImage: systemImage,
            accentColor: .purple,
            payload: id.rawValue,
            relevanceScore: relevanceScore
        )
    }
}

enum QPWindowCommands {
    static let all: [QPWindowCommand] = QPWindowCommand.ID.allCases.map { QPWindowCommand(id: $0) }

    static func items(matching query: String) -> [ALItem] {
        guard QPKeys.windowCommandsEnabled else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return [] }
        return all.compactMap { cmd -> (ALItem, Int)? in
            let fields = [cmd.title] + cmd.aliases
            guard let best = fields.compactMap({ QPSearch.score(query: trimmed, candidate: $0) }).max() else {
                return nil
            }
            return (cmd.asItem(relevanceScore: best), best)
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }

    static func command(forItemID id: String) -> QPWindowCommand? {
        guard id.hasPrefix("qp-win:") else { return nil }
        let raw = String(id.dropFirst("qp-win:".count))
        guard let cmdID = QPWindowCommand.ID(rawValue: raw) else { return nil }
        return QPWindowCommand(id: cmdID)
    }

    enum ExecutionResult {
        case succeeded
        case accessibilityPermissionRequired
        case noTargetWindow
    }

    @MainActor
    @discardableResult
    static func run(_ command: QPWindowCommand, targetApp: NSRunningApplication?) -> ExecutionResult {
        switch command.id {
        case .previousSpace:
            postKey(123, flags: .maskControl)
            return .succeeded
        case .nextSpace:
            postKey(124, flags: .maskControl)
            return .succeeded
        default:
            break
        }

        guard AXIsProcessTrusted() else {
            return .accessibilityPermissionRequired
        }

        guard let window = focusedWindow(of: targetApp) else { return .noTargetWindow }
        let screen = screenFor(window) ?? NSScreen.main
        guard let screen else { return .noTargetWindow }
        let visible = axVisibleFrame(for: screen)

        if command.id == .toggleFullscreen {
            var currentRef: CFTypeRef?
            let isFullscreen: Bool
            if AXUIElementCopyAttributeValue(window, "AXFullScreen" as CFString, &currentRef) == .success,
               let number = currentRef as? NSNumber {
                isFullscreen = number.boolValue
            } else {
                isFullscreen = false
            }
            AXUIElementSetAttributeValue(window, "AXFullScreen" as CFString, (!isFullscreen) as CFTypeRef)
            return .succeeded
        }

        let current = currentFrame(window) ?? visible
        if command.id == .restore, let saved = savedFrame(for: window) {
            apply(saved, to: window)
            return .succeeded
        }
        remember(current, for: window)

        // All coordinates below are in Quartz top-left space (y = 0 at top of visible frame).
        let frame: CGRect
        switch command.id {
        case .leftHalf: frame = slice(visible, x: 0, y: 0, w: 0.5, h: 1)
        case .rightHalf: frame = slice(visible, x: 0.5, y: 0, w: 0.5, h: 1)
        case .topHalf: frame = slice(visible, x: 0, y: 0, w: 1, h: 0.5)
        case .bottomHalf: frame = slice(visible, x: 0, y: 0.5, w: 1, h: 0.5)
        case .topLeftQuarter: frame = slice(visible, x: 0, y: 0, w: 0.5, h: 0.5)
        case .topRightQuarter: frame = slice(visible, x: 0.5, y: 0, w: 0.5, h: 0.5)
        case .bottomLeftQuarter: frame = slice(visible, x: 0, y: 0.5, w: 0.5, h: 0.5)
        case .bottomRightQuarter: frame = slice(visible, x: 0.5, y: 0.5, w: 0.5, h: 0.5)
        case .firstThird: frame = slice(visible, x: 0, y: 0, w: 1 / 3, h: 1)
        case .centerThird: frame = slice(visible, x: 1 / 3, y: 0, w: 1 / 3, h: 1)
        case .lastThird: frame = slice(visible, x: 2 / 3, y: 0, w: 1 / 3, h: 1)
        case .firstTwoThirds: frame = slice(visible, x: 0, y: 0, w: 2 / 3, h: 1)
        case .lastTwoThirds: frame = slice(visible, x: 1 / 3, y: 0, w: 2 / 3, h: 1)
        case .maximize: frame = visible
        case .almostMaximize:
            frame = visible.insetBy(dx: visible.width * 0.04, dy: visible.height * 0.04)
        case .center:
            frame = CGRect(
                x: visible.midX - current.width / 2,
                y: visible.midY - current.height / 2,
                width: current.width,
                height: current.height
            )
        case .centerHalf:
            frame = slice(visible, x: 0.25, y: 0, w: 0.5, h: 1)
        case .maximizeHeight:
            frame = CGRect(x: current.minX, y: visible.minY, width: current.width, height: visible.height)
        case .maximizeWidth:
            frame = CGRect(x: visible.minX, y: current.minY, width: visible.width, height: current.height)
        case .makeLarger:
            frame = clamped(current.insetBy(dx: -current.width * 0.05, dy: -current.height * 0.05), to: visible)
        case .makeSmaller:
            let shrunk = current.insetBy(dx: current.width * 0.05, dy: current.height * 0.05)
            frame = CGRect(
                x: shrunk.minX,
                y: shrunk.minY,
                width: max(200, shrunk.width),
                height: max(140, shrunk.height)
            )
        case .nextDisplay, .previousDisplay:
            frame = moveDisplay(current, from: screen, forward: command.id == .nextDisplay)
        case .restore, .toggleFullscreen, .previousSpace, .nextSpace:
            return .succeeded
        }
        apply(frame, to: window)
        return .succeeded
    }

    // MARK: - Coordinate conversion (Cocoa bottom-left <-> Quartz top-left)

    /// Height of the primary display (the screen with Cocoa origin (0, 0)),
    /// which defines the Quartz Y=0 reference axis across all displays.
    private static var primaryScreenHeight: CGFloat {
        let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first
        return primary?.frame.height ?? 0
    }

    static func axRect(fromCocoa rect: CGRect, primaryHeight: CGFloat? = nil) -> CGRect {
        let h = primaryHeight ?? primaryScreenHeight
        return CGRect(
            x: rect.minX,
            y: h - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }

    private static func axVisibleFrame(for screen: NSScreen) -> CGRect {
        axRect(fromCocoa: screen.visibleFrame)
    }

    private static func axFullFrame(for screen: NSScreen) -> CGRect {
        axRect(fromCocoa: screen.frame)
    }

    private static func clamped(_ rect: CGRect, to bounds: CGRect) -> CGRect {
        let w = min(rect.width, bounds.width)
        let h = min(rect.height, bounds.height)
        let x = min(max(rect.minX, bounds.minX), bounds.maxX - w)
        let y = min(max(rect.minY, bounds.minY), bounds.maxY - h)
        return CGRect(x: x, y: y, width: w, height: h)
    }

    // MARK: - AX helpers

    private static var memory: [String: CGRect] = [:]

    private static func focusedWindow(of app: NSRunningApplication?) -> AXUIElement? {
        let target = app ?? NSWorkspace.shared.frontmostApplication
        guard let target else { return nil }
        let axApp = AXUIElementCreateApplication(target.processIdentifier)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXFocusedWindowAttribute as CFString, &value) == .success,
              let window = value
        else { return nil }
        return unsafeBitCast(window, to: AXUIElement.self)
    }

    private static func currentFrame(_ window: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef
        else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(unsafeBitCast(posVal, to: AXValue.self), .cgPoint, &origin)
        AXValueGetValue(unsafeBitCast(sizeVal, to: AXValue.self), .cgSize, &size)
        return CGRect(origin: origin, size: size)
    }

    private static func apply(_ frame: CGRect, to window: AXUIElement) {
        // Set position -> size -> position so macOS apps that constrain frame
        // movement when moving across displays or resizing settle accurately.
        var origin = frame.origin
        var size = frame.size
        if let pos = AXValueCreate(.cgPoint, &origin) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, pos)
        }
        if let sz = AXValueCreate(.cgSize, &size) {
            AXUIElementSetAttributeValue(window, kAXSizeAttribute as CFString, sz)
        }
        if let pos = AXValueCreate(.cgPoint, &origin) {
            AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, pos)
        }
    }

    private static func slice(_ visible: CGRect, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat) -> CGRect {
        CGRect(
            x: visible.minX + visible.width * x,
            y: visible.minY + visible.height * y,
            width: visible.width * w,
            height: visible.height * h
        )
    }

    private static func screenFor(_ window: AXUIElement) -> NSScreen? {
        guard let frame = currentFrame(window) else { return NSScreen.main }
        return NSScreen.screens.max(by: {
            axFullFrame(for: $0).intersection(frame).area < axFullFrame(for: $1).intersection(frame).area
        })
    }

    private static func moveDisplay(_ current: CGRect, from screen: NSScreen, forward: Bool) -> CGRect {
        let screens = NSScreen.screens
        guard let idx = screens.firstIndex(where: { $0 === screen }), screens.count > 1 else { return current }
        let next = screens[(idx + (forward ? 1 : screens.count - 1)) % screens.count]
        let src = axVisibleFrame(for: screen)
        let dst = axVisibleFrame(for: next)
        guard src.width > 0, src.height > 0 else { return dst }
        let nx = dst.minX + (current.minX - src.minX) / src.width * dst.width
        let ny = dst.minY + (current.minY - src.minY) / src.height * dst.height
        let nw = min(current.width / src.width * dst.width, dst.width)
        let nh = min(current.height / src.height * dst.height, dst.height)
        return clamped(CGRect(x: nx, y: ny, width: nw, height: nh), to: dst)
    }

    private static func remember(_ frame: CGRect, for window: AXUIElement) {
        memory[windowKey(window)] = frame
    }

    private static func savedFrame(for window: AXUIElement) -> CGRect? {
        memory[windowKey(window)]
    }

    private static func windowKey(_ window: AXUIElement) -> String {
        var title: CFTypeRef?
        AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &title)
        return (title as? String) ?? String(describing: window)
    }

    private static func postKey(_ keyCode: CGKeyCode, flags: CGEventFlags) {
        let src = CGEventSource(stateID: .hidSystemState)
        let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false)
        down?.flags = flags
        up?.flags = flags
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}

private extension CGRect {
    var area: CGFloat { width * height }
}
