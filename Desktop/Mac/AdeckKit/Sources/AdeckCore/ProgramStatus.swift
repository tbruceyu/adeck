import Foundation

/// Operational state reported by a terminal program via OSC 7501.
public enum ProgramStatusState: String, Codable, Equatable, Sendable {
    case idle
    case working
    case done
    case blocked
    case error
    case clear
}

/// Specific user action requested when an OSC 7501 report has `state == .blocked`.
public enum ProgramStatusKind: String, Codable, Equatable, Sendable {
    case none
    case permission
    case question
    case auth
}

/// Validated OSC 7501 report forwarded from Ghostty's Zig core.
public struct ProgramStatusReport: Codable, Equatable, Sendable {
    public let state: ProgramStatusState
    public let kind: ProgramStatusKind
    public let progress: Int?
    public let id: String?
    public let app: String?
    public let title: String?
    public let message: String?

    public init(
        state: ProgramStatusState,
        kind: ProgramStatusKind = .none,
        progress: Int? = nil,
        id: String? = nil,
        app: String? = nil,
        title: String? = nil,
        message: String? = nil
    ) {
        self.state = state
        self.kind = kind
        self.progress = progress
        self.id = id
        self.app = app
        self.title = title
        self.message = message
    }
}

/// Stored record for one OSC 7501 `id` path (empty string represents the root record).
public struct ProgramStatusRecord: Equatable, Sendable {
    public let id: String
    public let state: ProgramStatusState
    public let kind: ProgramStatusKind
    public let progress: Int?
    public let app: String?
    public let title: String?
    public let message: String?
    public let updatedAt: Date

    public init(
        id: String,
        state: ProgramStatusState,
        kind: ProgramStatusKind,
        progress: Int?,
        app: String?,
        title: String?,
        message: String?,
        updatedAt: Date
    ) {
        self.id = id
        self.state = state
        self.kind = kind
        self.progress = progress
        self.app = app
        self.title = title
        self.message = message
        self.updatedAt = updatedAt
    }
}

/// Aggregated view of all OSC 7501 records currently active on a single terminal surface.
public struct ProgramStatusAggregate: Equatable, Sendable {
    public let agentStatus: AgentStatus
    public let rawState: ProgramStatusState
    public let blockedKind: ProgramStatusKind
    public let source: String
    public let progress: Int?
    public let title: String?
    public let message: String?
    public let isError: Bool
    public let updatedAt: Date

    public init(
        agentStatus: AgentStatus,
        rawState: ProgramStatusState,
        blockedKind: ProgramStatusKind,
        source: String,
        progress: Int?,
        title: String?,
        message: String?,
        isError: Bool,
        updatedAt: Date
    ) {
        self.agentStatus = agentStatus
        self.rawState = rawState
        self.blockedKind = blockedKind
        self.source = source
        self.progress = progress
        self.title = title
        self.message = message
        self.isError = isError
        self.updatedAt = updatedAt
    }
}

/// Maintains the OSC 7501 record tree for a single surface and derives a single
/// prioritized status summary according to the Program Status specification.
public struct ProgramStatusSurfaceState: Equatable, Sendable {
    public private(set) var records: [String: ProgramStatusRecord] = [:]

    public init() {}

    public var isEmpty: Bool { records.isEmpty }

    /// Apply one OSC 7501 report. Returns `true` when the surface transitions
    /// from an active (`working` / `blocked`) aggregate to `done`.
    /// Returning to `idle` (for example after startup initialization or a
    /// user-cancelled turn) settles the card without firing a completion alert.
    @discardableResult
    public mutating func apply(_ report: ProgramStatusReport, now: Date = Date()) -> Bool {
        let wasActive = aggregate()?.rawState.isActiveForCompletion == true
        let key = report.id ?? ""

        if report.state == .clear {
            if key.isEmpty {
                records.removeAll()
            } else {
                let prefix = key + "/"
                records = records.filter { existingKey, _ in
                    existingKey != key && !existingKey.hasPrefix(prefix)
                }
            }
            return false
        }

        records[key] = ProgramStatusRecord(
            id: key,
            state: report.state,
            kind: report.state == .blocked ? report.kind : .none,
            progress: (report.state == .working || report.state == .blocked) ? report.progress : nil,
            app: report.app,
            title: report.title,
            message: report.message,
            updatedAt: now
        )

        let nextRaw = aggregate()?.rawState
        return wasActive && nextRaw == .done
    }

    /// Clear `working` and `blocked` records when the shell returns to a prompt
    /// (OSC 133;A) or a nested command exits, per the OSC 7501 lifetime rules.
    /// Returns `true` if any record was removed.
    @discardableResult
    public mutating func clearLiveRecordsOnPromptReturn() -> Bool {
        let before = records.count
        records = records.filter { _, record in
            record.state != .working && record.state != .blocked
        }
        return records.count != before
    }

    /// Remove every record (e.g., on surface close or SSH disconnect).
    public mutating func clearAll() {
        records.removeAll()
    }

    /// Resolve `app` for `record`, inheriting from the nearest ancestor record
    /// when omitted, as required by OSC 7501.
    public func resolvedApp(for key: String) -> String? {
        if let app = records[key]?.app, !app.isEmpty {
            return app
        }
        var current = key
        while !current.isEmpty {
            if let slash = current.lastIndex(of: "/") {
                current = String(current[..<slash])
            } else {
                current = ""
            }
            if let app = records[current]?.app, !app.isEmpty {
                return app
            }
        }
        return nil
    }

    /// Compute the winning aggregate across all records on this surface.
    /// Priority order: `blocked > error > working > done > idle`, breaking ties
    /// by most recent update.
    public func aggregate() -> ProgramStatusAggregate? {
        guard let winner = records.values.max(by: { lhs, rhs in
            let lp = Self.priority(lhs.state)
            let rp = Self.priority(rhs.state)
            if lp != rp { return lp < rp }
            return lhs.updatedAt < rhs.updatedAt
        }) else {
            return nil
        }

        let appName = resolvedApp(for: winner.id) ?? records[""]?.app
        let normalizedSource = SessionSnapshot.normalizedSupportedSource(appName)
            ?? (appName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()).flatMap { $0.isEmpty ? nil : $0 }
            ?? "claude"

        let agentStatus: AgentStatus = switch winner.state {
        case .working: .running
        case .blocked:
            switch winner.kind {
            case .permission: .waitingApproval
            case .question, .auth, .none: .waitingQuestion
            }
        case .done, .idle, .error, .clear: .idle
        }

        return ProgramStatusAggregate(
            agentStatus: agentStatus,
            rawState: winner.state,
            blockedKind: winner.kind,
            source: normalizedSource,
            progress: winner.progress,
            title: winner.title ?? records[""]?.title,
            message: winner.message,
            isError: winner.state == .error,
            updatedAt: winner.updatedAt
        )
    }

    private static func priority(_ state: ProgramStatusState) -> Int {
        switch state {
        case .blocked: return 5
        case .error: return 4
        case .working: return 3
        case .done: return 2
        case .idle: return 1
        case .clear: return 0
        }
    }
}

private extension ProgramStatusState {
    var isActiveForCompletion: Bool {
        self == .working || self == .blocked
    }
}
