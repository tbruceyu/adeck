import AppKit
import OSLog
import AdeckCore

/// App-managed session persistence.
///
/// Session JSON is decoded into lightweight tab payloads first. Restored tabs
/// only materialize their terminal surfaces after the tab is selected, avoiding
/// PTY and renderer creation for background tabs during launch.
enum SessionPersistence {
    static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier!,
        category: "session-persistence")

    /// Bump when the on-disk schema changes incompatibly.
    private static let currentVersion = 1

    // MARK: - Autosave (force-quit resilience)

    private static var debounceWorkItem: DispatchWorkItem?
    private static var autosaveTimer: DispatchSourceTimer?
    private static let autosaveInterval: TimeInterval = 30
    private static let autosaveDebounce: TimeInterval = 3
    private static var isTerminating = false
    private static var pendingRestoreCount = 0
    private static var suppressedCloseDepth = 0

    @MainActor
    static var hasPendingRestore: Bool {
        pendingRestoreCount > 0
    }

    @MainActor
    static func startAutosave(configProvider: @escaping () -> String) {
        isTerminating = false
        // Replacing the periodic timer must not cancel a restore-time safety
        // save that is already waiting in `debounceWorkItem`.
        autosaveTimer?.cancel()
        autosaveTimer = nil
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + autosaveInterval, repeating: autosaveInterval)
        timer.setEventHandler { scheduleSave(configProvider: configProvider) }
        timer.resume()
        autosaveTimer = timer
    }

    @MainActor
    static func stopAutosave() {
        autosaveTimer?.cancel()
        autosaveTimer = nil
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
    }

    @MainActor
    static func scheduleSave(configProvider: @escaping () -> String) {
        guard !isTerminating else { return }
        debounceWorkItem?.cancel()
        let work = DispatchWorkItem {
            guard !isTerminating else { return }
            save(windowSaveState: configProvider(), isAutosave: true)
        }
        debounceWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + autosaveDebounce, execute: work)
    }

    /// Freeze close/autosave callbacks while the app captures its final open session.
    @MainActor
    static func beginTermination() {
        isTerminating = true
        stopAutosave()
    }

    /// Resume normal persistence if an interactive quit review is cancelled.
    @MainActor
    static func cancelTermination(configProvider: @escaping () -> String) {
        isTerminating = false
        save(windowSaveState: configProvider())
        startAutosave(configProvider: configProvider)
    }

    /// Snapshot the current session around a window-group close (single window,
    /// multi-tab window, or Close All Windows).
    ///
    /// When closing `controllers` leaves no other persistable terminal windows
    /// open, the full pre-close session is saved before teardown and per-tab
    /// close callbacks are suppressed so the last closed window's tabs survive
    /// on disk. When other windows remain open, intermediate per-tab writes are
    /// coalesced into a single post-close save of the remaining windows.
    @MainActor
    static func performWindowClose(
        closing controllers: [TerminalController],
        windowSaveState: String,
        body: () -> Void
    ) {
        guard !isTerminating, suppressedCloseDepth == 0 else {
            body()
            return
        }

        let closingIDs = Set(controllers.map(ObjectIdentifier.init))
        let hasRemainingOpenWindows = NSApplication.shared.windows.contains { window in
            guard let controller = window.windowController as? TerminalController else { return false }
            guard !closingIDs.contains(ObjectIdentifier(controller)) else { return false }
            guard controller.restorable, !controller.isClosingWindow else { return false }
            guard window.isVisible || window.isMiniaturized else { return false }
            guard window.contentView != nil else { return false }
            return controller.hasPersistableSession
        }

        if !hasRemainingOpenWindows {
            flushTitleMetadata()
            save(windowSaveState: windowSaveState)
        }

        suppressedCloseDepth += 1
        defer {
            suppressedCloseDepth -= 1
            if suppressedCloseDepth == 0, hasRemainingOpenWindows, !isTerminating {
                save(windowSaveState: windowSaveState)
            }
        }
        body()
    }

    /// An explicit terminal close must reach disk before its window-close callback returns.
    @MainActor
    static func terminalDidClose(windowSaveState: String) {
        guard !isTerminating, suppressedCloseDepth == 0 else { return }
        save(windowSaveState: windowSaveState)
    }

    // MARK: - On-disk model

    private struct SessionState: Codable {
        var version: Int
        var windows: [WindowState]
    }

    private struct WindowState: Codable {
        var tabs: [PersistedTabState]
        var focusedTabIndex: Int?
        var frame: CodableRect?
    }

    private struct CodableRect: Codable {
        var x: Double
        var y: Double
        var width: Double
        var height: Double

        init(_ rect: NSRect) {
            x = rect.origin.x
            y = rect.origin.y
            width = rect.size.width
            height = rect.size.height
        }

        var nsRect: NSRect {
            NSRect(x: x, y: y, width: width, height: height)
        }
    }

    /// A tab that is either still an opaque decoded payload or a live state
    /// ready to encode. Decoding never constructs a `SurfaceView`.
    struct PersistedTabState: Codable {
        private enum Storage {
            case payload(JSONValue)
            case live(TerminalRestorableState)
        }

        private let storage: Storage

        private init(storage: Storage) {
            self.storage = storage
        }

        init(from decoder: Decoder) throws {
            storage = .payload(try JSONValue(from: decoder))
        }

        init(live controller: TerminalController) {
            storage = .live(TerminalRestorableState(from: controller))
        }

        func encode(to encoder: Encoder) throws {
            switch storage {
            case .payload(let value): try value.encode(to: encoder)
            case .live(let state): try state.encode(to: encoder)
            }
        }

        func materialize() throws -> TerminalRestorableState {
            switch storage {
            case .live(let state): return state
            case .payload(let value):
                let data = try JSONEncoder().encode(value)
                return try JSONDecoder().decode(TerminalRestorableState.self, from: data)
            }
        }

        func mergingMutableMetadata(
            titleOverride: String?,
            tabColor: TerminalTabColor,
            rightSidebarSelectedModule: SidebarModule
        ) -> PersistedTabState {
            guard case .payload(let value) = storage else { return self }
            let merged = value
                .setting("titleOverride", to: titleOverride.map(JSONValue.string) ?? .null)
                .setting("tabColor", to: .integer(Int64(tabColor.rawValue)))
                .setting(
                    "rightSidebarSelectedModule",
                    to: .string(rightSidebarSelectedModule.rawValue))
            return PersistedTabState(storage: .payload(merged))
        }

        /// Keep saved agent identity even when a background tab never creates a surface.
        func mergingSavedAgentSessionHints(
            lookup: (String) -> RestoredAgentSession?
        ) -> PersistedTabState {
            guard let value = payload,
                  let tree = value.objectValue?["surfaceTree"],
                  let root = tree.objectValue?["root"] else { return self }

            func merge(_ node: JSONValue) -> JSONValue {
                if let view = node.objectValue?["view"] {
                    guard let record = view.objectValue,
                          let id = record["uuid"]?.stringValue.flatMap(UUID.init(uuidString:)),
                          let saved = lookup(id.uuidString) else { return node }
                    let missingIdentity = record["resumeAgentID"]?.stringValue == nil
                        || record["resumeSessionID"]?.stringValue == nil
                    if missingIdentity {
                        var updatedView = view
                            .setting("resumeAgentID", to: .string(saved.source))
                            .setting("resumeSessionID", to: .string(saved.sessionId))
                        if record["resumePermissionMode"]?.stringValue == nil,
                           let permissionMode = saved.permissionMode,
                           !permissionMode.isEmpty {
                            updatedView = updatedView.setting("resumePermissionMode", to: .string(permissionMode))
                        }
                        return node.setting("view", to: updatedView)
                    }
                    if record["resumePermissionMode"]?.stringValue == nil,
                       let existingAgentID = record["resumeAgentID"]?.stringValue,
                       AgentResumeCommand.canonicalAgentID(existingAgentID) == AgentResumeCommand.canonicalAgentID(saved.source),
                       let permissionMode = saved.permissionMode,
                       !permissionMode.isEmpty {
                        return node.setting("view", to: view.setting("resumePermissionMode", to: .string(permissionMode)))
                    }
                    return node
                }
                guard let split = node.objectValue?["split"] else { return node }
                var updated = split
                for key in ["left", "right"] {
                    if let child = split.objectValue?[key] {
                        updated = updated.setting(key, to: merge(child))
                    }
                }
                return node.setting("split", to: updated)
            }

            return PersistedTabState(storage: .payload(value.setting(
                "surfaceTree", to: tree.setting("root", to: merge(root)))))
        }

        /// Clear `wasAgentRunningAtSave` on all deferred panes while preserving
        /// manual resume metadata (`resumeAgentID`, `resumeSessionID`, flags).
        /// Used for non-upgrade restores so closing and reopening terminals never
        /// auto-resumes agents (nor carries stale live flags into a later upgrade).
        func clearingLiveRunningAgentFlags() -> PersistedTabState {
            guard let value = payload,
                  let tree = value.objectValue?["surfaceTree"],
                  let root = tree.objectValue?["root"] else { return self }

            func strip(_ node: JSONValue) -> JSONValue {
                if let view = node.objectValue?["view"] {
                    guard view.objectValue?["wasAgentRunningAtSave"] != nil else { return node }
                    return node.setting("view", to: view.removing("wasAgentRunningAtSave"))
                }
                guard let split = node.objectValue?["split"] else { return node }
                var updated = split
                for key in ["left", "right"] {
                    if let child = split.objectValue?[key] {
                        updated = updated.setting(key, to: strip(child))
                    }
                }
                return node.setting("split", to: updated)
            }

            return PersistedTabState(storage: .payload(value.setting(
                "surfaceTree", to: tree.setting("root", to: strip(root)))))
        }

        /// Value-only input for background preparation; live states never cross actors.
        var deferredPayload: JSONValue? { payload }

        struct SurfaceMetadata {
            let id: UUID
            let title: String?
            let workingDirectory: String?
            let isFocused: Bool
            let resumeAgentID: String?
        }

        /// Presentation data is available before a tab creates any terminal surfaces.
        var surfaceMetadata: [SurfaceMetadata] {
            guard let payload else { return [] }
            let focusedID = payload.objectValue?["focusedSurface"]?.stringValue.flatMap(UUID.init(uuidString:))
            let records = payload.objectValue?["surfaceTree"]?.objectValue?["root"]?.surfaceRecords ?? []
            let validRecords = records.compactMap { record -> (UUID, [String: JSONValue])? in
                guard let id = record["uuid"]?.stringValue.flatMap(UUID.init(uuidString:)) else { return nil }
                return (id, record)
            }
            let selectedID = validRecords.first(where: { $0.0 == focusedID })?.0 ?? validRecords.first?.0
            return validRecords.map { id, record in
                SurfaceMetadata(
                    id: id,
                    title: record["title"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 },
                    workingDirectory: record["pwd"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 },
                    isFocused: id == selectedID,
                    resumeAgentID: record["resumeAgentID"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 })
            }
        }

        var surfaceIDs: [UUID] {
            surfaceMetadata.map(\.id)
        }

        var savedTitle: String? {
            let surfaces = surfaceMetadata
            return surfaces.first(where: \.isFocused)?.title ?? surfaces.compactMap(\.title).first
        }

        var workingDirectory: String? {
            surfaceMetadata.first(where: \.isFocused)?.workingDirectory
        }

        func restoredTitle(latestTitle: String?) -> String {
            // Older builds cached the no-surface placeholder while configuring
            // deferred tabs. It must not hide the real title in the snapshot.
            titleOverride ?? latestTitle.flatMap { $0.isEmpty || $0 == "👻" ? nil : $0 } ?? savedTitle ?? "👻"
        }

        var titleOverride: String? {
            nonemptyString("titleOverride")
        }

        var tabColor: TerminalTabColor? {
            guard let raw = payload?.objectValue?["tabColor"]?.integerValue else { return nil }
            return TerminalTabColor(rawValue: Int(raw))
        }

        var rightSidebarSelectedModule: SidebarModule {
            nonemptyString("rightSidebarSelectedModule")
                .flatMap(SidebarModule.init(rawValue:)) ?? .agent
        }

        var effectiveFullscreenMode: FullscreenMode? {
            nonemptyString("effectiveFullscreenMode").flatMap(FullscreenMode.init(rawValue:))
        }

        /// True if any pane in this persisted tab had a live foreground coding
        /// agent running when the snapshot was captured.
        var hasLiveRunningAgent: Bool {
            let records = payload?.objectValue?["surfaceTree"]?.objectValue?["root"]?.surfaceRecords ?? []
            return records.contains { record in
                record["wasAgentRunningAtSave"]?.boolValue == true
                    && record["resumeAgentID"]?.stringValue?.isEmpty == false
                    && record["resumeSessionID"]?.stringValue?.isEmpty == false
            }
        }

        private var payload: JSONValue? {
            guard case .payload(let value) = storage else { return nil }
            return value
        }

        private func nonemptyString(_ key: String) -> String? {
            guard let value = payload?.objectValue?[key]?.stringValue, !value.isEmpty else { return nil }
            return value
        }
    }

    /// JSON container used to retain deferred tab payloads exactly at the schema
    /// level, including fields introduced by newer compatible versions.
    enum JSONValue: Codable, Equatable, Sendable {
        case object([String: JSONValue])
        case array([JSONValue])
        case string(String)
        case integer(Int64)
        case number(Double)
        case bool(Bool)
        case null

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if container.decodeNil() {
                self = .null
            } else if let value = try? container.decode(Bool.self) {
                self = .bool(value)
            } else if let value = try? container.decode(Int64.self) {
                self = .integer(value)
            } else if let value = try? container.decode(Double.self) {
                self = .number(value)
            } else if let value = try? container.decode(String.self) {
                self = .string(value)
            } else if let value = try? container.decode([String: JSONValue].self) {
                self = .object(value)
            } else if let value = try? container.decode([JSONValue].self) {
                self = .array(value)
            } else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "Unsupported JSON value")
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .object(let value): try container.encode(value)
            case .array(let value): try container.encode(value)
            case .string(let value): try container.encode(value)
            case .integer(let value): try container.encode(value)
            case .number(let value): try container.encode(value)
            case .bool(let value): try container.encode(value)
            case .null: try container.encodeNil()
            }
        }

        var objectValue: [String: JSONValue]? {
            guard case .object(let value) = self else { return nil }
            return value
        }

        var stringValue: String? {
            guard case .string(let value) = self else { return nil }
            return value
        }

        var integerValue: Int64? {
            guard case .integer(let value) = self else { return nil }
            return value
        }

        var boolValue: Bool? {
            guard case .bool(let value) = self else { return nil }
            return value
        }

        func setting(_ key: String, to value: JSONValue) -> JSONValue {
            guard case .object(var object) = self else { return self }
            object[key] = value
            return .object(object)
        }

        func removing(_ key: String) -> JSONValue {
            guard case .object(var object) = self else { return self }
            object.removeValue(forKey: key)
            return .object(object)
        }

        var surfaceRecords: [[String: JSONValue]] {
            var result: [[String: JSONValue]] = []
            collectSurfaceRecords(into: &result)
            return result
        }

        private func collectSurfaceRecords(into result: inout [[String: JSONValue]]) {
            guard let node = objectValue else { return }
            if let view = node["view"]?.objectValue {
                result.append(view)
            } else if let split = node["split"]?.objectValue {
                // Preserve split order and ignore unrelated UUID-bearing data
                // such as command history and future session metadata.
                split["left"]?.collectSurfaceRecords(into: &result)
                split["right"]?.collectSurfaceRecords(into: &result)
            }
        }
    }

    // MARK: - Paths

    static var fileURL: URL {
        let bundleID = Bundle.main.bundleIdentifier ?? "dev.adeck.mac"
        return FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(bundleID, isDirectory: true)
            .appendingPathComponent("session-state.json")
    }

    private static let writeQueue = DispatchQueue(
        label: "dev.adeck.mac.session-persistence", qos: .utility)

    // MARK: - Title metadata

    @MainActor
    static func updateTitleMetadata(surfaceIDs: [UUID], title: String) {
        SessionTitleMetadataStore.shared.update(surfaceIDs: surfaceIDs, title: title)
    }

    @MainActor
    static func latestTitle(for surfaceIDs: [UUID]) -> String? {
        SessionTitleMetadataStore.shared.title(for: surfaceIDs)
    }

    @MainActor
    static func flushTitleMetadata() {
        SessionTitleMetadataStore.shared.flush()
    }

    // MARK: - Save

    @MainActor
    static func save(windowSaveState: String, isAutosave: Bool = false) {
        guard windowSaveState != "never" else {
            clear()
            return
        }
        // Never overwrite the persisted snapshot while a deferred restore is
        // still queued to assemble its windows on the next runloop turn.
        guard !hasPendingRestore else {
            if !isAutosave {
                writeQueue.sync {}
            }
            return
        }

        Ghostty.SurfaceView.isEncodingAutosave = isAutosave
        defer { Ghostty.SurfaceView.isEncodingAutosave = false }

        var groups: [[TerminalController]] = []
        var seen = Set<ObjectIdentifier>()
        for window in NSApplication.shared.windows {
            guard let controller = window.windowController as? TerminalController else { continue }
            guard controller.restorable, !controller.isClosingWindow else { continue }
            guard window.isVisible || window.isMiniaturized else { continue }
            guard window.contentView != nil else { continue }
            guard controller.hasPersistableSession else { continue }
            let oid = ObjectIdentifier(controller)
            if seen.contains(oid) { continue }

            if let tabGroup = window.tabGroup, tabGroup.windows.count > 1 {
                var tabs: [TerminalController] = []
                for tabWindow in tabGroup.windows {
                    guard let tabController = tabWindow.windowController as? TerminalController,
                          tabController.restorable, !tabController.isClosingWindow,
                          tabWindow.contentView != nil,
                          tabController.hasPersistableSession else { continue }
                    seen.insert(ObjectIdentifier(tabController))
                    tabs.append(tabController)
                }
                if !tabs.isEmpty { groups.append(tabs) }
            } else {
                seen.insert(oid)
                groups.append([controller])
            }
        }

        let windows: [WindowState] = groups.map { tabs in
            let selectedWindow = tabs.first?.window?.tabGroup?.selectedWindow
            let focusedTabIndex = selectedWindow.flatMap { selected in
                tabs.firstIndex { $0.window == selected }
            }
            return WindowState(
                tabs: tabs.map { $0.persistedTabState },
                focusedTabIndex: focusedTabIndex,
                frame: tabs.first?.window.map { CodableRect($0.frame) })
        }

        guard !windows.isEmpty else {
            // Preserve the last saved session on disk when all windows are
            // closed (or before deferred restoration finishes) so reopening or
            // relaunching restores the last closed window/tab session. Explicit
            // opt-out (`windowSaveState == "never"`) is handled above via clear().
            if !isAutosave {
                writeQueue.sync {}
            }
            return
        }

        let state = SessionState(version: currentVersion, windows: windows)
        let data: Data
        do {
            data = try JSONEncoder().encode(state)
        } catch {
            logger.error("failed to encode session: \(error.localizedDescription, privacy: .public)")
            return
        }

        let url = fileURL
        let count = windows.count
        let write = {
            do {
                try FileManager.default.createDirectory(
                    at: url.deletingLastPathComponent(),
                    withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
                logger.info("saved session: \(count, privacy: .public) window(s)")
            } catch {
                logger.error("failed to save session: \(error.localizedDescription, privacy: .public)")
            }
        }
        if isAutosave {
            writeQueue.async(execute: write)
        } else {
            writeQueue.sync(execute: write)
        }
    }

    // MARK: - Restore

    @MainActor
    @discardableResult
    static func restore(
        _ ghostty: Ghostty.App,
        allowAutoResumeAgents: Bool = false
    ) -> Bool {
        guard let data = try? Data(contentsOf: fileURL) else { return false }
        return restore(ghostty, from: data, allowAutoResumeAgents: allowAutoResumeAgents)
    }

    @MainActor
    @discardableResult
    static func restore(
        _ ghostty: Ghostty.App,
        from data: Data,
        allowAutoResumeAgents: Bool = false
    ) -> Bool {
        // Keep the last known-good snapshot throughout restoration. The next
        // successful terminal save atomically replaces it, so a crash before
        // that save can still restore the previous session on the next launch.
        let state: SessionState
        do {
            state = try JSONDecoder().decode(SessionState.self, from: data)
        } catch {
            logger.error("failed to decode session: \(error.localizedDescription, privacy: .public)")
            return false
        }

        guard state.version == currentVersion else {
            logger.warning("session version mismatch: got \(state.version, privacy: .public)")
            return false
        }

        guard state.windows.contains(where: { !$0.tabs.isEmpty }) else { return false }
        // A reopen can arrive while AppKit is still committing the previous stack's
        // close transaction. Assemble the replacement after that presentation cycle.
        pendingRestoreCount += 1
        let observer = CFRunLoopObserverCreateWithHandler(
            kCFAllocatorDefault, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max
        ) { _, _ in
            DispatchQueue.main.async {
                defer { pendingRestoreCount -= 1 }
                guard !isTerminating else { return }
                restoreWindows(
                    ghostty,
                    state: state,
                    allowAutoResumeAgents: allowAutoResumeAgents
                )
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, CFRunLoopMode.commonModes)
        CFRunLoopWakeUp(CFRunLoopGetMain())
        return true
    }

    @MainActor
    private static func restoreWindows(
        _ ghostty: Ghostty.App,
        state: SessionState,
        allowAutoResumeAgents: Bool
    ) {
        (NSApp.delegate as? AppDelegate)?.promoteFromBackgroundLoginModeIfNeeded(activate: true)

        var restoredAny = false
        for windowState in state.windows {
            guard !windowState.tabs.isEmpty else { continue }

            var controllers: [TerminalController] = []
            for tabState in windowState.tabs {
                let controller = TerminalController(ghostty, withSurfaceTree: .init())
                controller.configurePendingRestoration(
                    tabState,
                    cachedTitle: tabState.restoredTitle(latestTitle: latestTitle(for: tabState.surfaceIDs)),
                    allowAutoResumeAgents: allowAutoResumeAgents)
                guard controller.window != nil else { continue }
                controllers.append(controller)
            }
            guard let baseController = controllers.first,
                  let baseWindow = baseController.window else { continue }

            // AppKit needs an ordered parent before assembling a native window stack.
            // Selecting an unshown child of an unshown parent can leave isVisible true
            // while WindowServer never orders the selected tab onto the screen.
            if let frame = windowState.frame {
                baseWindow.setFrame(frame.nsRect, display: false)
                baseWindow.constrainToScreen()
            }
            // Do not let AppKit auto-merge this parent into a previous (possibly
            // closing) stack while it is being presented. Membership is assembled below.
            let previousTabbingMode = baseWindow.tabbingMode
            baseWindow.tabbingMode = .disallowed
            baseWindow.orderFront(nil)
            baseWindow.tabbingMode = previousTabbingMode

            let trailingControllers = Array(controllers.dropFirst())
            let trailingWindows = trailingControllers.compactMap(\.window)
            let attachResult = baseWindow.appendTabbedWindowsInOrder(trailingWindows)
            let attachedSet = Set(attachResult.attached.map(ObjectIdentifier.init))
            var attachedControllers = [baseController]
            var standaloneControllers: [TerminalController] = []
            for controller in trailingControllers {
                guard let tabWindow = controller.window else { continue }
                if attachedSet.contains(ObjectIdentifier(tabWindow)) {
                    attachedControllers.append(controller)
                } else {
                    standaloneControllers.append(controller)
                }
            }

            let requestedIndex = windowState.focusedTabIndex ?? 0
            let selectedController = controllers.indices.contains(requestedIndex)
                ? controllers[requestedIndex]
                : baseController
            let groupedSelection = attachedControllers.contains { $0 === selectedController }
                ? selectedController
                : baseController
            for controller in controllers {
                controller.enablePendingRestorationActivation()
            }
            // Mount and populate the shared AppKit left rail and right sidebar on
            // the selected restored tab before ordering it front so restored
            // sessions always show every tab on frame 0 (even if the app is not
            // yet key/active when makeKeyAndOrderFront runs).
            if let groupedWindow = groupedSelection.window {
                groupedSelection.tabsModel?.rebuild(assumingSelected: groupedWindow)
                TabGroupChromeCoordinatorRegistry.shared.activate(
                    controller: groupedSelection,
                    in: groupedWindow
                )
                groupedWindow.makeKeyAndOrderFront(nil)
            }
            groupedSelection.activatePendingRestorationIfNeeded()

            // Eagerly materialize unselected background tabs that had a live running
            // coding agent at save time only during an upgrade relaunch (staggered so
            // launch stays responsive; capped to avoid CPU spikes on huge workspaces).
            // On normal launches/reopens, unselected tabs remain lazy and never auto-resume.
            let shouldEagerlyMaterializeLiveAgents = allowAutoResumeAgents
                && RecoveryCrashLoopGuard.shared.isAutoResumeAgentsEnabled
                && RecoveryCrashLoopGuard.shared.allowAutoContinue
            let liveBackgroundControllers: [TerminalController] = shouldEagerlyMaterializeLiveAgents
                ? attachedControllers.filter { controller in
                    controller !== groupedSelection && controller.persistedTabState.hasLiveRunningAgent
                }
                : []
            if !liveBackgroundControllers.isEmpty {
                let capped = Array(liveBackgroundControllers.prefix(12))
                Task { @MainActor in
                    for (idx, controller) in capped.enumerated() {
                        let delayMs = idx == 0 ? 180 : 100
                        try? await Task.sleep(nanoseconds: UInt64(delayMs) * 1_000_000)
                        guard !isTerminating else { return }
                        controller.materializePendingRestorationInBackground()
                    }
                }
            }

            // A failed native-tab attachment must degrade to a standalone
            // restored window rather than silently dropping the tab.
            for (offset, controller) in standaloneControllers.enumerated() {
                if let frame = windowState.frame, let window = controller.window {
                    var standaloneFrame = frame.nsRect
                    standaloneFrame.origin.x += CGFloat(24 * (offset + 1))
                    standaloneFrame.origin.y -= CGFloat(24 * (offset + 1))
                    window.setFrame(standaloneFrame, display: false)
                    window.constrainToScreen()
                }
                controller.activatePendingRestorationIfNeeded()
                controller.showWindow(nil)
            }
            selectedController.window?.makeKeyAndOrderFront(nil)
            restoredAny = true
        }

        if restoredAny {
            logger.info("restored session: \(state.windows.count, privacy: .public) window(s)")
            scheduleSave { ghostty.config.sessionRestore ? ghostty.config.windowSaveState : "never" }
        }
    }

    // MARK: - Clear

    @MainActor
    static func clear() {
        clearSessionFile()
        SessionTitleMetadataStore.shared.clear()
    }

    private static func clearSessionFile() {
        let url = fileURL
        writeQueue.sync { try? FileManager.default.removeItem(at: url) }
    }
}

@MainActor
final class SessionTitleMetadataStore {
    struct Entry: Codable {
        let title: String
        let updatedAt: TimeInterval
    }

    static let shared = SessionTitleMetadataStore()
    static let defaultsKey = "session-title-metadata-v1"
    private static let maximumEntries = 512
    private static let writeDelay: TimeInterval = 0.25

    private let defaults: UserDefaults
    private var entries: [String: Entry]
    private var pendingWrite: DispatchWorkItem?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.defaultsKey),
           let decoded = try? JSONDecoder().decode([String: Entry].self, from: data) {
            entries = decoded
        } else {
            entries = [:]
        }
    }

    func title(for surfaceIDs: [UUID]) -> String? {
        surfaceIDs
            .compactMap { entries[$0.uuidString] }
            .max { $0.updatedAt < $1.updatedAt }?
            .title
    }

    func update(surfaceIDs: [UUID], title: String) {
        guard !surfaceIDs.isEmpty, !title.isEmpty else { return }
        let now = Date().timeIntervalSince1970
        var changed = false
        for id in surfaceIDs {
            let key = id.uuidString
            if entries[key]?.title != title {
                entries[key] = Entry(title: title, updatedAt: now)
                changed = true
            }
        }
        guard changed else { return }
        evictIfNeeded()
        scheduleWrite()
    }

    func flush() {
        pendingWrite?.cancel()
        pendingWrite = nil
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    func clear() {
        pendingWrite?.cancel()
        pendingWrite = nil
        entries = [:]
        defaults.removeObject(forKey: Self.defaultsKey)
    }

    private func scheduleWrite() {
        pendingWrite?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        pendingWrite = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.writeDelay, execute: work)
    }

    private func evictIfNeeded() {
        guard entries.count > Self.maximumEntries else { return }
        let keysToRemove = entries
            .sorted { $0.value.updatedAt < $1.value.updatedAt }
            .prefix(entries.count - Self.maximumEntries)
            .map(\.key)
        for key in keysToRemove {
            entries.removeValue(forKey: key)
        }
    }
}
