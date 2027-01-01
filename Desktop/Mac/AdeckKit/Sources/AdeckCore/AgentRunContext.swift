import Foundation

public struct AgentRunContext: Codable, Equatable, Sendable {
    public enum Role: String, Codable, Sendable {
        case adeckDaemon = "adeck_daemon"
        case worker
        case providerSubagent = "provider_subagent"
        case standalone
    }

    public enum NotificationPolicy: String, Codable, Sendable {
        case rootOnly = "root_only"
        case silent
        case immediate
    }

    public let runID: String
    public let parentRunID: String?
    public let rootRunID: String
    public let definitionID: String?
    public let role: Role
    public let notificationPolicy: NotificationPolicy

    public init(
        runID: String,
        parentRunID: String?,
        rootRunID: String,
        definitionID: String?,
        role: Role,
        notificationPolicy: NotificationPolicy
    ) {
        self.runID = runID
        self.parentRunID = parentRunID
        self.rootRunID = rootRunID
        self.definitionID = definitionID
        self.role = role
        self.notificationPolicy = notificationPolicy
    }

    public var isManagedChild: Bool {
        role == .worker || role == .providerSubagent
    }

    public static func decode(from object: [String: Any]) -> AgentRunContext? {
        let containers = [
            object,
            object["adeck_run_context"] as? [String: Any] ?? [:],
            object["_adeck_run_context"] as? [String: Any] ?? [:],
        ]
        for container in containers {
            guard let runID = firstString(container, keys: ["run_id", "runID", "_adeck_run_id"]),
                  let rootRunID = firstString(
                    container,
                    keys: ["root_run_id", "rootRunID", "_adeck_root_run_id"]
                  ),
                  let rawRole = firstString(container, keys: ["role", "_adeck_role"]),
                  let role = Role(rawValue: rawRole),
                  let rawPolicy = firstString(
                    container,
                    keys: ["notification_policy", "notificationPolicy", "_adeck_notification_policy"]
                  ),
                  let policy = NotificationPolicy(rawValue: rawPolicy)
            else { continue }
            return AgentRunContext(
                runID: runID,
                parentRunID: firstString(
                    container,
                    keys: ["parent_run_id", "parentRunID", "_adeck_parent_run_id"]
                ),
                rootRunID: rootRunID,
                definitionID: firstString(
                    container,
                    keys: ["definition_id", "definitionID", "_adeck_definition_id"]
                ),
                role: role,
                notificationPolicy: policy
            )
        }
        return nil
    }

    private static func firstString(_ object: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = object[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }
        return nil
    }
}

public enum AgentNotificationPresentation: Equatable, Sendable {
    case suppressChild
    case presentRoot(rootRunID: String)
    case presentStandalone
}

public enum AgentNotificationAggregationPolicy {
    public static func presentation(for context: AgentRunContext?) -> AgentNotificationPresentation {
        guard let context else { return .presentStandalone }
        switch context.notificationPolicy {
        case .silent:
            return .suppressChild
        case .rootOnly:
            return context.isManagedChild
                ? .suppressChild
                : .presentRoot(rootRunID: context.rootRunID)
        case .immediate:
            return context.role == .adeckDaemon
                ? .presentRoot(rootRunID: context.rootRunID)
                : .presentStandalone
        }
    }
}
