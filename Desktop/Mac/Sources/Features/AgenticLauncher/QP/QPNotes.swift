import AppKit
import SwiftUI

struct QPNote: Hashable, Identifiable {
    let id: String
    let name: String
    let path: String
    let preview: String

    func asItem(relevanceScore: Int? = nil) -> ALItem {
        ALItem(
            id: "qp-note:\(id)",
            kind: .note,
            title: name,
            subtitle: preview.isEmpty ? String(localized: "Note") : preview,
            systemImage: "text.page",
            accentColor: .green,
            payload: path,
            relevanceScore: relevanceScore
        )
    }
}

enum QPNotes {
    private static let cacheLock = NSLock()
    private static var cachedNotes: [QPNote]?
    private static var cachedDirMtime: Date?

    static var directory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        let dir = base
            .appendingPathComponent(Bundle.main.bundleIdentifier ?? "dev.adeck.mac", isDirectory: true)
            .appendingPathComponent("agentic-launcher", isDirectory: true)
            .appendingPathComponent("notes", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func invalidateCache() {
        cacheLock.lock()
        cachedNotes = nil
        cachedDirMtime = nil
        cacheLock.unlock()
    }

    static func all() -> [QPNote] {
        let dir = directory
        let mtime = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        cacheLock.lock()
        if let cachedNotes, cachedDirMtime == mtime {
            cacheLock.unlock()
            return cachedNotes
        }
        cacheLock.unlock()

        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let loaded = urls
            .filter { $0.pathExtension.lowercased() == "md" }
            .sorted {
                let a = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let b = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return a > b
            }
            .map { url in
                let raw = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
                let snippet = raw
                    .split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .first { !$0.isEmpty }
                    .map { String($0.prefix(80)) } ?? ""
                return QPNote(
                    id: url.lastPathComponent,
                    name: url.deletingPathExtension().lastPathComponent,
                    path: url.path,
                    preview: snippet
                )
            }
        cacheLock.lock()
        cachedNotes = loaded
        cachedDirMtime = mtime
        cacheLock.unlock()
        return loaded
    }

    static func items(matching query: String) -> [ALItem] {
        guard QPKeys.notesEnabled else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespaces)
        let notes = all()
        if trimmed.isEmpty { return notes.prefix(6).map { $0.asItem() } }
        return notes.compactMap { note -> (ALItem, Int)? in
            let titleScore = QPSearch.score(query: trimmed, candidate: note.name)
            let previewScore = note.preview.isEmpty
                ? nil
                : QPSearch.score(query: trimmed, candidate: note.preview).map { max(1, $0 / 2) }
            guard let best = [titleScore, previewScore].compactMap({ $0 }).max() else { return nil }
            return (note.asItem(relevanceScore: best), best)
        }
        .sorted { $0.1 > $1.1 }
        .map(\.0)
    }

    @MainActor
    static func open(_ path: String) {
        QPNotesPanel.shared.open(path: path)
    }

    @MainActor
    static func showLastOrCreate() {
        if let first = all().first {
            open(first.path)
        } else {
            open(create().path)
        }
    }

    @discardableResult
    static func create(name: String? = nil) -> QPNote {
        let base = (name?.trimmingCharacters(in: .whitespaces).isEmpty == false)
            ? name!.trimmingCharacters(in: .whitespaces)
            : String(localized: "Untitled Note")
        var file = directory.appendingPathComponent("\(base).md")
        var n = 2
        while FileManager.default.fileExists(atPath: file.path) {
            file = directory.appendingPathComponent("\(base) \(n).md")
            n += 1
        }
        try? "".write(to: file, atomically: true, encoding: .utf8)
        invalidateCache()
        return QPNote(
            id: file.lastPathComponent,
            name: file.deletingPathExtension().lastPathComponent,
            path: file.path,
            preview: ""
        )
    }

    @discardableResult
    static func rename(path: String, to newName: String) -> String? {
        let clean = newName
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "/", with: "-")
        guard !clean.isEmpty else { return nil }
        let src = URL(fileURLWithPath: path)
        let dst = src.deletingLastPathComponent().appendingPathComponent("\(clean).md")
        guard src.path != dst.path, !FileManager.default.fileExists(atPath: dst.path) else { return nil }
        do {
            try FileManager.default.moveItem(at: src, to: dst)
            invalidateCache()
            return dst.path
        } catch {
            return nil
        }
    }

    @discardableResult
    static func delete(path: String) -> Bool {
        do {
            try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
            invalidateCache()
            return true
        } catch {
            return false
        }
    }
}

/// Floating Markdown notes panel backed by the embedded Winc editor engine
/// (replaces legacy `NSTextView` and guarantees flush-on-switch / flush-on-hide).
@MainActor
final class QPNotesPanel: NSObject, NSWindowDelegate {
    static let shared = QPNotesPanel()

    private var panel: NSPanel?
    private var editorController: WincEditorController?
    private var currentPath: String?
    private var escapeMonitor: Any?

    func open(path: String) {
        flush()
        currentPath = path
        let panel = panel ?? makePanel()
        self.panel = panel
        _ = editorController?.openFile(path: path, initialMode: .source)
        panel.title = (path as NSString).lastPathComponent
        panel.makeKeyAndOrderFront(nil)
        editorController?.focus()
    }

    func hide() {
        flush()
        panel?.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 540, height: 400),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.delegate = self
        panel.setFrameAutosaveName("AgenticLauncher.NotesPanel")

        let controller = WincEditorController(
            fontSize: 13.0,
            initialSize: CGSize(width: 540, height: 372)
        )
        controller.onSaved = {
            QPNotes.invalidateCache()
        }
        editorController = controller

        let host = NSHostingView(rootView: WincEditorView(controller: controller))
        host.translatesAutoresizingMaskIntoConstraints = false
        let content = NSView()
        content.addSubview(host)
        NSLayoutConstraint.activate([
            host.topAnchor.constraint(equalTo: content.topAnchor, constant: 28),
            host.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            host.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: content.trailingAnchor),
        ])
        panel.contentView = content

        if escapeMonitor == nil {
            escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let panel = self.panel, panel.isKeyWindow else { return event }
                if EscapeClosableWindow.shouldDismiss(for: event) {
                    self.hide()
                    return nil
                }
                return event
            }
        }
        return panel
    }

    func windowWillClose(_ notification: Notification) {
        flush()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        flush()
        sender.orderOut(nil)
        return false
    }

    func windowDidResignKey(_ notification: Notification) {
        flush()
    }

    private func flush() {
        guard currentPath != nil, let controller = editorController else { return }
        if controller.snapshot.isDirty {
            _ = controller.save()
        }
    }
}
