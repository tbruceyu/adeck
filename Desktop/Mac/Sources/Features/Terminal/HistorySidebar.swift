import AppKit
import Combine
import SwiftUI

/// One entry in the history sidebar: a single command block. The command text
/// is the exact line the user typed, reported by shell integration (OSC 633;E
/// / OSC 133;C) or scraped from OSC 133 input-marked cells — no prompt prefix.
struct HistoryItem: Identifiable, Equatable {
    /// Opaque, stable locator from the core (jump target).
    let index: UInt64
    /// The exact typed command.
    let command: String
    /// Terminal working directory after the command, if known.
    let cwdAfter: String?
    /// Unix timestamp when the command was recorded.
    let timestamp: Date?
    /// Whether this command changed the terminal working directory.
    let directoryChanged: Bool
    /// True if this entry was decoded from a persisted session rather than
    /// captured live from the core. Restored entries have no live pin, so
    /// jump-to-block is not available for them.
    var isRestored: Bool = false
    /// False when the prompt pin has left scrollback (or the entry was
    /// restored). The command stays listed; tapping does not jump.
    var isJumpable: Bool = true

    var id: UInt64 { index }
}

/// A command history entry persisted across session save/restore. The core's
/// live history (tracked pins into the page list) can't be serialized, so we
/// snapshot the display fields here and rehydrate them into read-only
/// `HistoryItem`s on restore.
struct PersistedHistoryItem: Codable, Sendable {
    let command: String
    let cwdAfter: String?
    let timestampSecs: Int64?
    let directoryChanged: Bool
}

/// Backs the history sidebar tab for a single terminal surface.
@MainActor
final class HistorySidebarModel: ObservableObject {
    @Published private(set) var items: [HistoryItem] = []

    private weak var surfaceView: Ghostty.SurfaceView?
    private var eventCancellables: Set<AnyCancellable> = []
    private let eventCoalescer = BoundedEventCoalescer(
        delay: .milliseconds(100),
        maximumDelay: .milliseconds(300))
    private var isVisible = false

    /// Returns the pane that currently owns the keyboard in this window.
    /// Ground truth is AppKit first-responder (not SwiftUI FocusedValue).
    var resolveFocusedSurface: (() -> Ghostty.SurfaceView?)?

    deinit {
        let coalescer = eventCoalescer
        Task { @MainActor in coalescer.cancel() }
    }

    func bind(to surfaceView: Ghostty.SurfaceView?) {
        // Ignore a transient nil (terminal lost focus): keep the existing
        // binding so the history doesn't blank out.
        guard let surfaceView else { return }
        if self.surfaceView === surfaceView {
            if isVisible { refresh() }
            return
        }
        self.surfaceView = surfaceView
        if isVisible { refresh() }
    }

    /// Re-point at AppKit's current first-responder surface in this window.
    func resyncToFocusedSurface() {
        guard let resolve = resolveFocusedSurface, let live = resolve() else {
            if isVisible { refresh() }
            return
        }
        bind(to: live)
    }

    /// Observe only while the History module is visible. Scrollbar updates are
    /// included because pruning can invalidate command pins without a command
    /// finishing.
    func startObserving() {
        guard !isVisible else { return }
        isVisible = true
        resyncToFocusedSurface()

        let center = NotificationCenter.default
        observe(center.publisher(for: .ghosttyCommandDidFinish)) { [weak self] note in
            self?.eventBelongsToBoundSurface(note) == true
        }
        observe(center.publisher(for: .ghosttySurfaceWorkingDirectory)) { [weak self] note in
            self?.eventBelongsToBoundSurface(note) == true
        }
        observe(center.publisher(for: .ghosttyDidUpdateScrollbar)) { [weak self] note in
            self?.eventBelongsToBoundSurface(note) == true
        }
        center.publisher(for: .ghosttySurfaceDidBecomeFocused)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self,
                      let posted = note.object as? Ghostty.SurfaceView,
                      self.surfaceView == nil || posted.window === self.surfaceView?.window
                else { return }
                self.bind(to: posted)
            }
            .store(in: &eventCancellables)
    }

    func stopObserving() {
        isVisible = false
        eventCancellables.removeAll()
        eventCoalescer.cancel()
    }

    private func observe<P: Publisher>(
        _ publisher: P,
        matches: @escaping (P.Output) -> Bool
    ) where P.Failure == Never, P.Output == Notification {
        publisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self, matches(note) else { return }
                self.eventCoalescer.submit { [weak self] in self?.refresh() }
            }
            .store(in: &eventCancellables)
    }

    private func eventBelongsToBoundSurface(_ note: Notification) -> Bool {
        guard let surfaceView else { return false }
        if let posted = note.object as? Ghostty.SurfaceView {
            return posted === surfaceView
        }
        return note.userInfo?[Notification.Name.SurfaceIDKey] as? String == surfaceView.id.uuidString
    }

    func refresh() {
        if let resolve = resolveFocusedSurface, let live = resolve(), live !== surfaceView {
            surfaceView = live
        }

        let liveItems: [HistoryItem] = surfaceView?.surfaceModel.map { model in
            model.commandBlocks().compactMap { block in
                let command = block.command.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !command.isEmpty else { return nil }
                return HistoryItem(
                    index: block.index,
                    command: command,
                    cwdAfter: block.cwdAfter,
                    timestamp: block.timestamp,
                    directoryChanged: block.directoryChanged,
                    isJumpable: block.hasInputMarker)
            }
        } ?? []

        // Restored (persisted) history has no live pin, so it can't be captured
        // by the core. Keep showing it below the live items (it's older), so a
        // restored session's prior commands stay visible even after the user
        // runs new commands. Both lists are newest-first, so live goes on top.
        let restored = surfaceView?.restoredCommandHistory ?? []
        let refreshedItems = liveItems + Self.makeRestoredItems(restored)
        if items != refreshedItems { items = refreshedItems }
    }

    /// Convert persisted entries (oldest-first) into display items (newest
    /// first) with synthetic, collision-free ids counting down from UInt64.max.
    private static func makeRestoredItems(_ persisted: [PersistedHistoryItem]) -> [HistoryItem] {
        var result: [HistoryItem] = []
        result.reserveCapacity(persisted.count)
        var syntheticIndex = UInt64.max
        for entry in persisted.reversed() {
            let command = entry.command.trimmingCharacters(in: .whitespacesAndNewlines)
            if command.isEmpty { continue }
            result.append(HistoryItem(
                index: syntheticIndex,
                command: command,
                cwdAfter: entry.cwdAfter,
                timestamp: entry.timestampSecs.map { Date(timeIntervalSince1970: TimeInterval($0)) },
                directoryChanged: entry.directoryChanged,
                isRestored: true,
                isJumpable: false))
            syntheticIndex -= 1
        }
        return result
    }

    func jump(to item: HistoryItem) {
        // Restored entries and scrolled-off pins have no live anchor.
        guard item.isJumpable, !item.isRestored else { return }
        surfaceView?.surfaceModel?.jumpToBlock(item.index)
    }

    func insertCommandIntoTerminal(_ command: String) {
        let normalized = ALCommandText.normalized(command)
        guard !normalized.isEmpty else { return }
        resyncToFocusedSurface()
        guard let surfaceView, !surfaceView.processExited, let model = surfaceView.surfaceModel else {
            return
        }
        surfaceView.presentAndFocus()
        model.sendText(normalized)
    }

    func runCommandInTerminal(_ command: String) {
        let normalized = ALCommandText.normalized(command)
        guard !normalized.isEmpty else { return }
        resyncToFocusedSurface()
        guard let surfaceView, !surfaceView.processExited, let model = surfaceView.surfaceModel else {
            return
        }
        surfaceView.presentAndFocus()
        model.sendText(normalized)
        model.sendKeyEvent(.init(key: .enter))
    }

}

// MARK: - Views

struct HistoryPanel: View {
    @ObservedObject var model: HistorySidebarModel
    @State private var searchQuery = ""

    private var filteredItems: [HistoryItem] {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return model.items }
        return model.items.filter { item in
            item.command.localizedCaseInsensitiveContains(query)
                || (item.cwdAfter?.localizedCaseInsensitiveContains(query) == true)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if !model.items.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                    TextField(String(localized: "Filter commands…"), text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11))
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color.primary.opacity(0.05))
                )
                .padding(.horizontal, 8)
                .padding(.vertical, 6)

                Divider()
            }

            if model.items.isEmpty {
                HistoryEmptyView()
            } else if filteredItems.isEmpty {
                VStack(spacing: 6) {
                    Spacer()
                    Text(String(localized: "No matching commands"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView(.vertical) {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(filteredItems) { item in
                            HistoryRow(
                                model: model,
                                item: item
                            )
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .onAppear { model.startObserving() }
        .onDisappear { model.stopObserving() }
    }
}

private struct HistoryEmptyView: View {
    var body: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 28))
                .foregroundStyle(.secondary)
            Text("No history")
                .font(.headline)
            Text("Run a few commands and they will appear here. Built-in shell integration reports each command as you execute it.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct HistoryRow: View {
    @ObservedObject var model: HistorySidebarModel
    let item: HistoryItem

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: item.isJumpable ? "chevron.right.circle" : "circle")
                        .font(.system(size: 11))

                    Text(item.command)
                        .font(.system(size: 12, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if let timestamp = item.timestamp {
                        Text(timestamp, format: .dateTime.hour().minute())
                            .font(.system(size: 10, weight: .medium))
                    }
                }

                if item.directoryChanged, let cwdAfter = item.cwdAfter, !cwdAfter.isEmpty {
                    let directoryName = URL(fileURLWithPath: cwdAfter).lastPathComponent
                    HStack(spacing: 4) {
                        Image(systemName: "folder")
                            .font(.system(size: 9))
                        Text(directoryName.isEmpty ? cwdAfter : directoryName)
                            .font(.system(size: 10, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(item.isJumpable ? 0.12 : 0.08), in: Capsule())
                    .padding(.leading, 17)
                }
            }
            .foregroundStyle(item.isJumpable
                ? Color.primary
                : Color(nsColor: .disabledControlTextColor))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .contentShape(Rectangle())
        .modifier(HistoryRowJumpModifier(enabled: item.isJumpable) {
            model.jump(to: item)
        })
        .help(rowTooltip)
        .contextMenu {
            if item.isJumpable {
                Button {
                    model.jump(to: item)
                } label: {
                    Label(String(localized: "Jump to Command"), systemImage: "arrow.turn.down.right")
                }
                Divider()
            }
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.command, forType: .string)
            } label: {
                Label(String(localized: "Copy Command"), systemImage: "doc.on.doc")
            }
            Button {
                model.insertCommandIntoTerminal(item.command)
            } label: {
                Label(String(localized: "Insert into Terminal"), systemImage: "text.insert")
            }
            Button {
                model.runCommandInTerminal(item.command)
            } label: {
                Label(String(localized: "Run Again"), systemImage: "play")
            }
            if let cwd = item.cwdAfter, !cwd.isEmpty {
                Divider()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cwd, forType: .string)
                } label: {
                    Label(String(localized: "Copy Working Directory"), systemImage: "doc.on.doc")
                }
                if FileManager.default.fileExists(atPath: cwd) {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: cwd)])
                    } label: {
                        Label(String(localized: "Reveal Directory in Finder"), systemImage: "folder")
                    }
                }
            }
        }
        .accessibilityAddTraits(item.isJumpable ? .isButton : [])
        .accessibilityHint(item.isJumpable
            ? String(localized: "Jump to this command in the terminal")
            : String(localized: "This command is no longer in the terminal scrollback"))
    }

    private var rowTooltip: String {
        if let cwd = item.cwdAfter, !cwd.isEmpty {
            return "\(item.command)\n\(cwd)"
        }
        return item.command
    }
}

/// Tap-to-jump only when the command is still on screen. Scrolled-off
/// rows stay visible but are not a click target.
private struct HistoryRowJumpModifier: ViewModifier {
    let enabled: Bool
    let action: () -> Void

    func body(content: Content) -> some View {
        if enabled {
            content
                .contentShape(Rectangle())
                .onTapGesture(perform: action)
        } else {
            content
        }
    }
}
