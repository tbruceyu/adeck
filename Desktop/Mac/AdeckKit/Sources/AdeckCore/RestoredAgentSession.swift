import Foundation

/// Saved resume identity, kept separately from sessions that still own a live CLI.
public struct RestoredAgentSession: Equatable, Sendable {
    public let surfaceId: String
    public let sessionId: String
    public let source: String
    public let lastActivity: Date
    public let permissionMode: String?

    public init?(
        surfaceId: String?,
        sessionId: String,
        providerSessionId: String?,
        source: String,
        lastActivity: Date,
        permissionMode: String? = nil
    ) {
        guard let surfaceId, let surfaceUUID = UUID(uuidString: surfaceId),
              let source = SessionSnapshot.normalizedSupportedSource(source) else { return nil }
        let providerId = providerSessionId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let sessionId = providerId.flatMap { SessionSnapshot.isSyntheticSessionId($0) ? nil : $0 }
            ?? sessionId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !SessionSnapshot.isSyntheticSessionId(sessionId) else { return nil }
        let normalizedPermissionMode = permissionMode?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.surfaceId = surfaceUUID.uuidString
        self.sessionId = sessionId
        self.source = source
        self.lastActivity = lastActivity
        self.permissionMode = (normalizedPermissionMode?.isEmpty == false) ? normalizedPermissionMode : nil
    }

    public static func latestBySurface(_ records: [Self]) -> [String: Self] {
        records.reduce(into: [:]) { result, record in
            if let previous = result[record.surfaceId], previous.lastActivity >= record.lastActivity { return }
            result[record.surfaceId] = record
        }
    }
}
