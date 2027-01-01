import AppKit
import Darwin
import Foundation
import os

/// Runs session preview in a sibling Adeck process so a layout hang cannot
/// freeze the terminal. The child heartbeats the main run loop; if that beat
/// stops, the child `_exit`s and the parent keeps running.
enum AgentSessionPreviewProcess {
    private static let bundlePrefix = Bundle.main.bundleIdentifier ?? "dev.adeck.mac"
    static let environmentKey = "ADECK_PREVIEW_SESSION"
    static let activateNotification = Notification.Name("\(bundlePrefix).preview.activate")
    static let closeNotification = Notification.Name("\(bundlePrefix).preview.close")
    static let resumeNotification = Notification.Name("\(bundlePrefix).preview.resume")
    static let queryKey = "query"
    static let matchCaseKey = "matchCase"
    static let matchWholeWordKey = "matchWholeWord"
    static let useRegularExpressionKey = "useRegularExpression"
    static let turnIDKey = "turnID"
    static let agentIDKey = "agentID"
    static let workingDirectoryKey = "workingDirectory"
    static let targetKey = "target"
    static let actionKey = "action"

    /// Distinguished status so the parent can tell a watchdog abort from Quit.
    static let hungExitStatus: Int32 = 74

    static var isPreviewInstance: Bool {
        ProcessInfo.processInfo.environment[environmentKey] != nil
    }

    /// `isolated-session-preview` is off by default so details open in-process.
    static func shouldSpawnProcess(
        isPreviewInstance: Bool,
        isolatedPreviewEnabled: Bool
    ) -> Bool {
        !isPreviewInstance && isolatedPreviewEnabled
    }

    @MainActor
    static var isIsolatedPreviewEnabled: Bool {
        (NSApp.delegate as? AppDelegate)?.ghostty.config.isolatedSessionPreview ?? false
    }

    @MainActor
    private static var running: [String: Process] = [:]
    private static var activateObserver: (any NSObjectProtocol)?
    private static var closeObserver: (any NSObjectProtocol)?
    @MainActor
    private static var resumeObserver: (any NSObjectProtocol)?

    struct Payload: Codable, Equatable, Sendable {
        var id: String
        var sourceID: String
        var sourceDisplayName: String
        var sourceColorHex: String?
        var title: String
        var transcriptPath: String
        var lastModified: Date
        var isRunning: Bool
        var titleIsSummary: Bool
        var isRemote: Bool?
        var remoteEndpoint: RemoteWorkspaceEndpoint?
        var workingDirectory: String?
        var searchQuery: String
        var searchMatchCase: Bool
        var searchMatchWholeWord: Bool
        var searchUseRegularExpression: Bool
        var scrollToTurnID: String?
        /// Parent process: match the terminal palette so the child does not
        /// follow macOS light mode when `window-theme` is `system`.
        var usesDarkAppearance: Bool

        init(
            record: AgentSessionRecord,
            workingDirectory: String? = nil,
            searchQuery: String,
            searchOptions: AgentSessionSearchOptions,
            scrollToTurnID: String? = nil,
            usesDarkAppearance: Bool = false
        ) {
            id = record.id
            sourceID = record.source.id
            sourceDisplayName = record.source.displayName
            sourceColorHex = record.source.colorHex
            title = record.title
            transcriptPath = record.transcriptPath
            lastModified = record.lastModified
            isRunning = record.isRunning
            titleIsSummary = record.titleIsSummary
            isRemote = record.isRemote
            remoteEndpoint = record.remoteEndpoint
            self.workingDirectory = workingDirectory
            self.searchQuery = searchQuery
            searchMatchCase = searchOptions.matchCase
            searchMatchWholeWord = searchOptions.matchWholeWord
            searchUseRegularExpression = searchOptions.useRegularExpression
            self.scrollToTurnID = scrollToTurnID
            self.usesDarkAppearance = usesDarkAppearance
        }

        var record: AgentSessionRecord {
            AgentSessionRecord(
                id: id,
                source: AgentSource(
                    id: sourceID,
                    displayName: sourceDisplayName,
                    colorHex: sourceColorHex
                ),
                title: title,
                transcriptPath: transcriptPath,
                lastModified: lastModified,
                isRunning: isRunning,
                titleIsSummary: titleIsSummary,
                isRemote: isRemote,
                remoteEndpoint: remoteEndpoint
            )
        }

        var searchOptions: AgentSessionSearchOptions {
            AgentSessionSearchOptions(
                matchCase: searchMatchCase,
                matchWholeWord: searchMatchWholeWord,
                useRegularExpression: searchUseRegularExpression
            )
        }
    }

    @MainActor
    static func open(
        record: AgentSessionRecord,
        workingDirectory: String? = nil,
        searchQuery: String,
        searchOptions: AgentSessionSearchOptions,
        scrollToTurnID: String? = nil
    ) {
        if !shouldSpawnProcess(
            isPreviewInstance: isPreviewInstance,
            isolatedPreviewEnabled: isIsolatedPreviewEnabled
        ) {
            AgentSessionDetailWindowController.presentInProcess(
                record: record,
                workingDirectory: workingDirectory,
                initialSearchQuery: searchQuery,
                initialSearchOptions: searchOptions,
                initialScrollToTurnID: scrollToTurnID,
                over: isPreviewInstance
                    ? NSApp.keyWindow
                    : (NSApp.currentEvent?.window ?? NSApp.keyWindow)
            )
            return
        }

        ensureResumeObserver()

        if let child = running[record.id], child.isRunning {
            postActivate(
                recordID: record.id,
                query: searchQuery,
                options: searchOptions,
                scrollToTurnID: scrollToTurnID
            )
            return
        }

        do {
            let url = try writePayload(
                Payload(
                    record: record,
                    workingDirectory: workingDirectory,
                    searchQuery: searchQuery,
                    searchOptions: searchOptions,
                    scrollToTurnID: scrollToTurnID,
                    usesDarkAppearance: IsolatedPreviewHost.currentChromeIsDark
                )
            )
            let process = Process()
            process.executableURL = Bundle.main.executableURL
            var environment = ProcessInfo.processInfo.environment
            environment[environmentKey] = url.path
            process.environment = environment
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { finished in
                Task { @MainActor in
                    running[record.id] = nil
                    try? FileManager.default.removeItem(at: url)
                    if finished.terminationStatus == hungExitStatus {
                        Self.logger.info("session preview \(record.id, privacy: .public) aborted after a hang")
                    }
                }
            }
            try process.run()
            running[record.id] = process
        } catch {
            logger.error("failed to spawn session preview: \(error.localizedDescription, privacy: .public)")
            AgentSessionDetailWindowController.presentInProcess(
                record: record,
                workingDirectory: workingDirectory,
                initialSearchQuery: searchQuery,
                initialSearchOptions: searchOptions,
                initialScrollToTurnID: scrollToTurnID,
                over: NSApp.currentEvent?.window ?? NSApp.keyWindow
            )
        }
    }

    @MainActor
    static func requestResume(
        agentID: String,
        sessionID: String,
        workingDirectory: String?,
        remoteEndpoint: RemoteWorkspaceEndpoint? = nil,
        record: AgentSessionRecord? = nil,
        target: AgentSessionLaunchTarget = .newTerminal
    ) {
        let resolvedTarget: AgentSessionLaunchTarget = (target == .visual) ? .visual : .newTerminal
        if isPreviewInstance {
            var info: [String: Any] = [
                agentIDKey: agentID,
                targetKey: resolvedTarget.rawValue,
                actionKey: "resume",
            ]
            if let workingDirectory, !workingDirectory.isEmpty {
                info[workingDirectoryKey] = workingDirectory
            }
            DistributedNotificationCenter.default().postNotificationName(
                resumeNotification,
                object: sessionID,
                userInfo: info,
                deliverImmediately: true
            )
            return
        }
        AgentSessionActions.resumeSession(
            agentID: agentID,
            sessionID: sessionID,
            workingDirectory: workingDirectory,
            remoteEndpoint: remoteEndpoint,
            transcriptPath: record?.transcriptPath,
            record: record,
            target: resolvedTarget
        )
    }

    @MainActor
    static func requestFork(
        agentID: String,
        sessionID: String,
        workingDirectory: String?,
        remoteEndpoint: RemoteWorkspaceEndpoint? = nil,
        record: AgentSessionRecord? = nil,
        target: AgentSessionLaunchTarget = .newTerminal
    ) {
        let resolvedTarget: AgentSessionLaunchTarget = (target == .visual) ? .visual : .newTerminal
        if isPreviewInstance {
            var info: [String: Any] = [
                agentIDKey: agentID,
                targetKey: resolvedTarget.rawValue,
                actionKey: "fork",
            ]
            if let workingDirectory, !workingDirectory.isEmpty {
                info[workingDirectoryKey] = workingDirectory
            }
            DistributedNotificationCenter.default().postNotificationName(
                resumeNotification,
                object: sessionID,
                userInfo: info,
                deliverImmediately: true
            )
            return
        }
        AgentSessionActions.forkSession(
            agentID: agentID,
            sessionID: sessionID,
            workingDirectory: workingDirectory,
            remoteEndpoint: remoteEndpoint,
            transcriptPath: record?.transcriptPath,
            target: resolvedTarget,
            liveSurface: record.flatMap { AgentSessionActions.activeSurface(for: $0) }
        )
    }

    @MainActor
    private static func ensureResumeObserver() {
        guard resumeObserver == nil else { return }
        resumeObserver = DistributedNotificationCenter.default().addObserver(
            forName: resumeNotification,
            object: nil,
            queue: .main
        ) { notification in
            guard let sessionID = notification.object as? String,
                  let agentID = notification.userInfo?[agentIDKey] as? String else { return }
            let workingDirectory = notification.userInfo?[workingDirectoryKey] as? String
            let targetRaw = notification.userInfo?[targetKey] as? String
            let target = targetRaw.flatMap(AgentSessionLaunchTarget.init(rawValue:)) ?? .newTerminal
            let action = (notification.userInfo?[actionKey] as? String) ?? "resume"
            Task { @MainActor in
                if action == "fork" {
                    AgentSessionActions.forkSession(
                        agentID: agentID,
                        sessionID: sessionID,
                        workingDirectory: workingDirectory,
                        target: target
                    )
                } else {
                    AgentSessionActions.resumeSession(
                        agentID: agentID,
                        sessionID: sessionID,
                        workingDirectory: workingDirectory,
                        target: target
                    )
                }
            }
        }
    }

    @MainActor
    static func startHost() {
        guard let path = ProcessInfo.processInfo.environment[environmentKey] else {
            NSApp.terminate(nil)
            return
        }
        let url = URL(fileURLWithPath: path)
        do {
            let data = try Data(contentsOf: url)
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            let payload = try decoder.decode(Payload.self, from: data)
            try? FileManager.default.removeItem(at: url)
            IsolatedPreviewHost.applyTerminalAppearance(
                preferredDark: payload.usesDarkAppearance
            )
            NSApp.setActivationPolicy(.accessory)
            HangWatchdog.start()
            observeActivate(recordID: payload.id)
            observeClose(recordID: payload.id)
            AgentSessionDetailWindowController.presentInProcess(
                record: payload.record,
                workingDirectory: payload.workingDirectory,
                initialSearchQuery: payload.searchQuery,
                initialSearchOptions: payload.searchOptions,
                initialScrollToTurnID: payload.scrollToTurnID,
                over: nil
            )
        } catch {
            logger.error("failed to load session preview payload: \(error.localizedDescription, privacy: .public)")
            NSApp.terminate(nil)
        }
    }

    @MainActor
    static func terminate(sessionID: String) {
        if let process = running[sessionID], process.isRunning {
            process.terminate()
        }
        running[sessionID] = nil
        DistributedNotificationCenter.default().postNotificationName(
            closeNotification,
            object: sessionID,
            userInfo: nil,
            deliverImmediately: true
        )
        AgentSessionDetailWindowController.close(sessionID: sessionID)
    }

    @MainActor
    static func terminateAll() {
        let ids = Array(running.keys)
        for id in ids {
            terminate(sessionID: id)
        }
        AgentSessionDetailWindowController.closeAll()
    }

    static func quitIfPreviewWindowClosed(_: String) {
        guard isPreviewInstance else { return }
        NSApp.terminate(nil)
    }

    private static func postActivate(
        recordID: String,
        query: String,
        options: AgentSessionSearchOptions,
        scrollToTurnID: String? = nil
    ) {
        var userInfo: [String: Any] = [
            queryKey: query,
            matchCaseKey: options.matchCase,
            matchWholeWordKey: options.matchWholeWord,
            useRegularExpressionKey: options.useRegularExpression,
        ]
        if let scrollToTurnID {
            userInfo[turnIDKey] = scrollToTurnID
        }
        DistributedNotificationCenter.default().postNotificationName(
            activateNotification,
            object: recordID,
            userInfo: userInfo,
            deliverImmediately: true
        )
    }

    private static func observeClose(recordID: String) {
        if let closeObserver {
            DistributedNotificationCenter.default().removeObserver(closeObserver)
        }
        closeObserver = DistributedNotificationCenter.default().addObserver(
            forName: closeNotification,
            object: recordID,
            queue: .main
        ) { _ in
            NSApp.terminate(nil)
        }
    }

    private static func observeActivate(recordID: String) {
        if let activateObserver {
            DistributedNotificationCenter.default().removeObserver(activateObserver)
        }
        activateObserver = DistributedNotificationCenter.default().addObserver(
            forName: activateNotification,
            object: recordID,
            queue: .main
        ) { notification in
            let info = notification.userInfo ?? [:]
            let query = info[queryKey] as? String ?? ""
            var options = AgentSessionSearchOptions()
            options.matchCase = info[matchCaseKey] as? Bool ?? false
            options.matchWholeWord = info[matchWholeWordKey] as? Bool ?? false
            options.useRegularExpression = info[useRegularExpressionKey] as? Bool ?? false
            let targetTurnID = info[turnIDKey] as? String
            AgentSessionDetailWindowController.activateIfPresented(
                sessionID: recordID,
                searchQuery: query,
                searchOptions: options,
                scrollToTurnID: targetTurnID
            )
        }
    }

    private static func writePayload(_ payload: Payload) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(bundlePrefix)-preview-\(payload.id).json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(payload).write(to: url, options: .atomic)
        return url
    }

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "SessionPreview"
    )
}

/// Background thread watches a main-queue heartbeat. AppKit cannot dismiss a
/// window from that thread, so a hung preview process exits instead of pinning
/// the Dock "Not Responding" state on the terminal.
enum HangWatchdog {
    struct State {
        var lastHeartbeat: Date
        private(set) var menuTrackingDepth = 0
        /// When the last tracked menu stopped tracking. A menu item's action runs
        /// *after* tracking ends, so aborting right then would kill the preview
        /// while the user's click is still being handled.
        private(set) var lastMenuTrackingEnd: Date?

        mutating func heartbeat(at date: Date) {
            lastHeartbeat = date
        }

        mutating func menuTrackingDidBegin(at date: Date) {
            menuTrackingDepth += 1
            lastHeartbeat = date
        }

        mutating func menuTrackingDidEnd(at date: Date) {
            menuTrackingDepth = max(0, menuTrackingDepth - 1)
            lastMenuTrackingEnd = date
            lastHeartbeat = date
        }

        func shouldAbort(at date: Date, stallLimit: TimeInterval) -> Bool {
            guard menuTrackingDepth == 0 else { return false }
            // Give a just-selected menu item's action time to finish before a
            // missing heartbeat counts as a stall.
            if let lastMenuTrackingEnd,
               date.timeIntervalSince(lastMenuTrackingEnd) < Self.menuSettlingLimit {
                return false
            }
            return date.timeIntervalSince(lastHeartbeat) >= stallLimit
        }

        /// Seconds of silence after menu tracking ends that never trip the
        /// watchdog: the item's action is running during this window.
        static let menuSettlingLimit: TimeInterval = 2.0
    }

    private static let stallLimit: TimeInterval = 3.0

    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "dev.adeck.mac",
        category: "HangWatchdog"
    )

    static func start(pauseWhileMenusAreTracking: Bool = false) {
        let beat = OSAllocatedUnfairLock(initialState: State(lastHeartbeat: Date()))
        if pauseWhileMenusAreTracking {
            // Deliver synchronously on the posting thread (`queue: nil`). With
            // `queue: .main` these fire through OperationQueue.main, which does
            // not drain while a menu runs its nested tracking loop — so
            // "tracking began" arrived only after the menu closed and the
            // watchdog aborted the preview in the meantime.
            NotificationCenter.default.addObserver(
                forName: NSMenu.didBeginTrackingNotification,
                object: nil,
                queue: nil
            ) { _ in
                beat.withLock { $0.menuTrackingDidBegin(at: Date()) }
            }
            NotificationCenter.default.addObserver(
                forName: NSMenu.didEndTrackingNotification,
                object: nil,
                queue: nil
            ) { _ in
                beat.withLock { $0.menuTrackingDidEnd(at: Date()) }
            }
        }
        let timer = Timer(timeInterval: 0.2, repeats: true) { _ in
            beat.withLock { $0.heartbeat(at: Date()) }
        }
        RunLoop.main.add(timer, forMode: .common)
        DispatchQueue.global(qos: .utility).async {
            while true {
                Thread.sleep(forTimeInterval: 0.4)
                let stalledFor = beat.withLock {
                    $0.shouldAbort(at: Date(), stallLimit: stallLimit) ? $0 : nil
                }
                if let stalledState = stalledFor {
                    HangWatchdog.logger.error(
                        """
                        aborting preview after main-thread stall \
                        (idle=\(Date().timeIntervalSince(stalledState.lastHeartbeat), privacy: .public)s, \
                        menuTrackingDepth=\(stalledState.menuTrackingDepth, privacy: .public))
                        """
                    )
                    Darwin._exit(AgentSessionPreviewProcess.hungExitStatus)
                }
            }
        }
    }
}
