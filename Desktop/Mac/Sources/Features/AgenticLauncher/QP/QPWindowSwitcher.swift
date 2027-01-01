import AppKit
import ApplicationServices
import CoreGraphics

/// Represents a live, focusable desktop window across running macOS applications.
struct QPWindowEntry: Identifiable, Hashable, Sendable {
    let windowNumber: CGWindowID
    let ownerPID: pid_t
    let ownerName: String
    let title: String

    var id: String { "\(ownerPID):\(windowNumber)" }

    var displayTitle: String {
        title.isEmpty ? ownerName : title
    }

    func asItem(relevanceScore: Int? = nil) -> ALItem {
        ALItem(
            id: "qp-switch-win:\(id)",
            kind: .openWindow,
            title: displayTitle,
            subtitle: ownerName,
            systemImage: "macwindow.on.rectangle",
            accentColor: .purple,
            payload: "\(ownerPID)|\(title)",
            relevanceScore: relevanceScore
        )
    }
}

/// Lists and activates open desktop windows across macOS applications.
enum QPWindowSwitcher {
    static func openWindows() -> [QPWindowEntry] {
        guard let rawList = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements],
            kCGNullWindowID
        ) as? [[String: Any]] else {
            return []
        }
        let ownPID = ProcessInfo.processInfo.processIdentifier
        var seen = Set<String>()
        var results: [QPWindowEntry] = []
        for entry in rawList {
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
            guard layer == 0 else { continue }
            guard let pid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  pid != ownPID,
                  let owner = entry[kCGWindowOwnerName as String] as? String,
                  !owner.isEmpty
            else { continue }
            let number = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value ?? 0
            let title = (entry[kCGWindowName as String] as? String ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if let bounds = entry[kCGWindowBounds as String] as? [String: Any],
               let width = (bounds["Width"] as? NSNumber)?.doubleValue,
               let height = (bounds["Height"] as? NSNumber)?.doubleValue,
               width < 80 || height < 40 {
                continue
            }
            let dedupKey = "\(pid):\(title.isEmpty ? String(number) : title)"
            guard seen.insert(dedupKey).inserted else { continue }
            results.append(QPWindowEntry(
                windowNumber: number,
                ownerPID: pid,
                ownerName: owner,
                title: title
            ))
        }
        return results
    }

    static func items(matching query: String) -> [ALItem] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let windows = openWindows()
        if trimmed.isEmpty {
            return windows.map { $0.asItem() }
        }
        return windows.compactMap { entry -> (ALItem, Int)? in
            let fields = [entry.title, entry.ownerName, "\(entry.ownerName) \(entry.title)"]
                .filter { !$0.isEmpty }
            guard let best = fields.compactMap({ QPSearch.score(query: trimmed, candidate: $0) }).max() else {
                return nil
            }
            return (entry.asItem(relevanceScore: best), best)
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }

    @MainActor
    @discardableResult
    static func focus(payload: String) -> Bool {
        let parts = payload.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false)
        guard let pidRaw = parts.first, let pid = pid_t(pidRaw) else { return false }
        let title = parts.count > 1 ? String(parts[1]) : ""
        guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
        app.unhide()
        app.activate(options: [])

        guard AXIsProcessTrusted() else { return true }
        let axApp = AXUIElementCreateApplication(pid)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let axWindows = windowsRef as? [AXUIElement]
        else { return true }

        if !title.isEmpty {
            for win in axWindows {
                var titleRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(win, kAXTitleAttribute as CFString, &titleRef) == .success,
                   let winTitle = titleRef as? String,
                   winTitle == title {
                    AXUIElementPerformAction(win, kAXRaiseAction as CFString)
                    AXUIElementSetAttributeValue(win, kAXMainAttribute as CFString, true as CFTypeRef)
                    return true
                }
            }
        }
        if let first = axWindows.first {
            AXUIElementPerformAction(first, kAXRaiseAction as CFString)
        }
        return true
    }
}
