import Combine
import Foundation

/// A user's customization of one directory group in the vertical tab rail.
struct TabGroupCustomization: Codable, Equatable {
    /// Replaces the directory's own name in the group header.
    var name: String?

    /// Replaces the automatically assigned hue for the group's frame and label.
    var color: TerminalTabColor?

    /// Whether this carries nothing worth persisting, so the entry can be dropped.
    var isEmpty: Bool {
        (name?.isEmpty ?? true) && (color ?? .none) == .none
    }
}

/// Persists the name and color a user picks for a directory group in the
/// vertical tab rail.
///
/// Groups have no identity of their own: they are recomputed from the tabs'
/// working directories on every rebuild, so a group only exists while at least
/// one tab sits in that directory. The absolute directory path is therefore the
/// key, which also means reopening a project later restores the customization.
/// Remote directories are namespaced by host so the same path on two machines
/// stays distinct.
@MainActor
final class TabGroupCustomizationStore: ObservableObject {
    static let shared = TabGroupCustomizationStore()

    /// UserDefaults key holding the JSON-encoded path-to-customization map.
    static let defaultsKey = "VerticalTabRailGroupCustomizations"

    @Published private(set) var entries: [String: TabGroupCustomization]

    private let stateDatabase: AdeckStateDatabase?
    private let fallbackDefaults: UserDefaults?

    init(
        database: AdeckStateDatabase = .shared,
        legacyDefaults: UserDefaults? = .standard
    ) {
        self.stateDatabase = database
        self.fallbackDefaults = nil
        if let legacyDefaults {
            database.importLegacyWorkspaceGroupPrefsIfNeeded(
                from: legacyDefaults,
                defaultsKey: Self.defaultsKey
            )
        }
        self.entries = database.loadAllWorkspaceGroupPrefs()
    }

    /// Legacy UserDefaults-backed initializer kept for isolated tests.
    init(defaults: UserDefaults) {
        self.stateDatabase = nil
        self.fallbackDefaults = defaults
        self.entries = Self.decode(defaults.data(forKey: Self.defaultsKey))
    }

    /// The persistence key for a group, or `nil` when the group has no path to
    /// key off (the bucket holding tabs whose shell hasn't reported a pwd yet).
    static func key(path: String, host: String?) -> String? {
        guard !path.isEmpty else { return nil }
        guard let host, !host.isEmpty else { return path }
        return "\(host):\(path)"
    }

    func customization(for key: String?) -> TabGroupCustomization? {
        guard let key else { return nil }
        return entries[key]
    }

    /// The user's name for a group, or `nil` when it still uses the directory's.
    func name(for key: String?) -> String? {
        guard let name = customization(for: key)?.name, !name.isEmpty else { return nil }
        return name
    }

    /// The user's color for a group; `.none` means the automatic hue applies.
    func color(for key: String?) -> TerminalTabColor {
        customization(for: key)?.color ?? .none
    }

    /// Sets the group's name. Blank input clears the override.
    func setName(_ name: String?, for key: String) {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        update(key) { $0.name = (trimmed?.isEmpty ?? true) ? nil : trimmed }
    }

    /// Sets the group's color. `.none` clears the override.
    func setColor(_ color: TerminalTabColor, for key: String) {
        update(key) { $0.color = color == .none ? nil : color }
    }

    private func update(_ key: String, _ mutate: (inout TabGroupCustomization) -> Void) {
        var entry = entries[key] ?? TabGroupCustomization()
        mutate(&entry)

        if entry.isEmpty {
            guard entries.removeValue(forKey: key) != nil else { return }
        } else {
            guard entries[key] != entry else { return }
            entries[key] = entry
        }

        if let stateDatabase {
            stateDatabase.setWorkspaceGroupPref(entry, forKey: key)
        } else {
            persistToFallbackDefaults()
        }
    }

    private func persistToFallbackDefaults() {
        guard let fallbackDefaults,
              let data = try? JSONEncoder().encode(entries) else { return }
        fallbackDefaults.set(data, forKey: Self.defaultsKey)
    }

    private static func decode(_ data: Data?) -> [String: TabGroupCustomization] {
        guard let data,
              let decoded = try? JSONDecoder().decode(
                [String: TabGroupCustomization].self, from: data)
        else { return [:] }
        return decoded
    }
}

/// Persisted collapse state for project & sub-project groups in the left sidebar.
/// All groups default to expanded so newly opened workspaces show their tabs immediately.
@MainActor
final class TabGroupCollapseStore: ObservableObject {
    static let shared = TabGroupCollapseStore()
    static let defaultsKey = "VerticalTabRailCollapsedGroupIDs"

    @Published private(set) var collapsedGroupIDs: Set<String>

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.collapsedGroupIDs = Set(defaults.stringArray(forKey: Self.defaultsKey) ?? [])
    }

    func isCollapsed(_ groupID: String) -> Bool {
        collapsedGroupIDs.contains(groupID)
    }

    func toggleCollapsed(_ groupID: String) {
        if collapsedGroupIDs.contains(groupID) {
            collapsedGroupIDs.remove(groupID)
        } else {
            collapsedGroupIDs.insert(groupID)
        }
        persist()
    }

    func expand(_ groupID: String) {
        guard collapsedGroupIDs.remove(groupID) != nil else { return }
        persist()
    }

    func setCollapsed(_ collapsed: Bool, for groupID: String) {
        if collapsed {
            guard collapsedGroupIDs.insert(groupID).inserted else { return }
        } else {
            guard collapsedGroupIDs.remove(groupID) != nil else { return }
        }
        persist()
    }

    private func persist() {
        defaults.set(Array(collapsedGroupIDs).sorted(), forKey: Self.defaultsKey)
    }
}
