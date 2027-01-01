import AppKit

struct QPUninstallTarget: Hashable {
    let appPath: String
    let bundleID: String?
    let name: String

    func asItem() -> ALItem {
        ALItem(
            id: "qp-uninstall:\(appPath)",
            kind: .uninstall,
            title: name,
            subtitle: String(localized: "Uninstall"),
            systemImage: "trash",
            accentColor: .orange,
            payload: appPath
        )
    }
}

enum QPUninstall {
    private static func isProtectedApp(_ path: String) -> Bool {
        if path.hasPrefix("/System/") { return true }
        let ownPath = URL(fileURLWithPath: Bundle.main.bundlePath).standardizedFileURL.path
        let candidate = URL(fileURLWithPath: path).standardizedFileURL.path
        return candidate == ownPath
    }

    static func items(from apps: [ALSearchResult], matching query: String) -> [ALItem] {
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let eligible = apps.filter { !isProtectedApp($0.path) }
        let source = trimmed.isEmpty ? Array(eligible.prefix(40)) : eligible.filter {
            let name = ALAppNameCache.shared.displayName(forPath: $0.path, fallback: $0.displayName)
            return QPSearch.match(query: trimmed, candidate: name) != nil
        }
        return source.prefix(60).map { r in
            let name = ALAppNameCache.shared.displayName(forPath: r.path, fallback: r.displayName)
            return QPUninstallTarget(appPath: r.path, bundleID: bundleID(for: r.path), name: name).asItem()
        }
    }

    @MainActor
    static func uninstall(appPath: String) {
        guard !isProtectedApp(appPath) else { return }
        let name = ALAppNameCache.shared.displayName(
            forPath: appPath,
            fallback: (appPath as NSString).lastPathComponent
        )
        let leftovers = relatedPaths(appPath: appPath)
        let allPaths = [appPath] + leftovers
        let totalBytes = allPaths.reduce(Int64(0)) { $0 + directorySize(atPath: $1) }
        let sizeText = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = String(localized: "Uninstall App")
        alert.informativeText = String(
            format: String(localized: "Move %@ and %d related items (%@) to the Trash?"),
            name,
            leftovers.count,
            sizeText
        )

        let previewLines = allPaths.prefix(20).map { ($0 as NSString).abbreviatingWithTildeInPath }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 380, height: min(160, max(54, previewLines.count * 18 + 12))))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let listText = NSTextField(wrappingLabelWithString: previewLines.joined(separator: "\n"))
        listText.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        listText.isSelectable = true
        listText.frame = NSRect(x: 0, y: 0, width: 360, height: max(54, previewLines.count * 18 + 12))
        scroll.documentView = listText
        alert.accessoryView = scroll

        alert.addButton(withTitle: String(localized: "Move to Trash"))
        alert.addButton(withTitle: String(localized: "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let urls = allPaths.map { URL(fileURLWithPath: $0) }
        NSWorkspace.shared.recycle(urls) { _, error in
            if let error {
                NSLog("[QuickPalette] uninstall failed: \(error.localizedDescription)")
            }
        }
    }

    private static func bundleID(for appPath: String) -> String? {
        Bundle(path: appPath)?.bundleIdentifier
    }

    private static func directorySize(atPath path: String) -> Int64 {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let attrs = try? fm.attributesOfItem(atPath: path)
            return (attrs?[.size] as? Int64) ?? 0
        }
        guard let enumerator = fm.enumerator(
            at: URL(fileURLWithPath: path),
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return 0 }
        var total: Int64 = 0
        var scanned = 0
        for case let fileURL as URL in enumerator {
            scanned += 1
            if scanned > 4_000 { break }
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    private static func matchesBundleID(_ itemName: String, bundleID: String) -> Bool {
        let lowerItem = itemName.lowercased()
        let lowerBid = bundleID.lowercased()
        if lowerItem == lowerBid { return true }
        if lowerItem.hasPrefix(lowerBid + ".") { return true }
        // Group containers often use `<TEAMID>.<bundleID>`.
        if lowerItem.hasSuffix("." + lowerBid) { return true }
        return false
    }

    private static func relatedPaths(appPath: String) -> [String] {
        guard let bid = bundleID(for: appPath), !bid.isEmpty else { return [] }
        let home = NSHomeDirectory()
        let roots = [
            "\(home)/Library/Preferences",
            "\(home)/Library/Caches",
            "\(home)/Library/Application Support",
            "\(home)/Library/Logs",
            "\(home)/Library/Saved Application State",
            "\(home)/Library/Containers",
            "\(home)/Library/Group Containers",
            "\(home)/Library/HTTPStorages",
            "\(home)/Library/WebKit",
        ]
        var found: [String] = []
        let fm = FileManager.default
        for root in roots {
            guard let items = try? fm.contentsOfDirectory(atPath: root) else { continue }
            for item in items where matchesBundleID(item, bundleID: bid) {
                found.append((root as NSString).appendingPathComponent(item))
            }
        }
        return found
    }
}
