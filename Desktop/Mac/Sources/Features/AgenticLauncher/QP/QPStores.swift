import Foundation

struct QPAlias: Codable, Hashable, Identifiable {
    var id: String { alias }
    var alias: String
    var target: String
}

struct QPCustomCommand: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var command: String
    var keyword: String

    init(id: String = UUID().uuidString, name: String, command: String, keyword: String = "") {
        self.id = id
        self.name = name
        self.command = command
        self.keyword = keyword
    }
}

struct QPQuicklink: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var destination: String
    var keyword: String

    init(id: String = UUID().uuidString, name: String, destination: String, keyword: String = "") {
        self.id = id
        self.name = name
        self.destination = destination
        self.keyword = keyword
    }

    var needsArgument: Bool {
        destination.contains("{query}") || destination.contains("{argument}")
    }
}

enum QPJSONStore {
    static func load<T: Decodable>(_ type: T.Type, key: String, fallback: T) -> T {
        guard let data = UserDefaults.standard.data(forKey: key) else { return fallback }
        return (try? JSONDecoder().decode(T.self, from: data)) ?? fallback
    }

    static func save<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

enum QPFavorites {
    private static let lock = NSLock()
    private static var cached: [String]?

    static func all() -> [String] {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let loaded = UserDefaults.standard.stringArray(forKey: QPKeys.favorites) ?? []
        cached = loaded
        return loaded
    }

    static func save(_ items: [String]) {
        UserDefaults.standard.set(items, forKey: QPKeys.favorites)
        lock.lock()
        cached = items
        lock.unlock()
    }

    static func contains(_ path: String) -> Bool {
        all().contains(path)
    }

    static func toggle(_ path: String) {
        var items = all()
        if let idx = items.firstIndex(of: path) {
            items.remove(at: idx)
        } else {
            items.insert(path, at: 0)
        }
        save(items)
    }

    static func invalidateCache() {
        lock.lock()
        cached = nil
        lock.unlock()
    }
}

enum QPAliases {
    private static let lock = NSLock()
    private static var cached: [QPAlias]?

    static func all() -> [QPAlias] {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let loaded = QPJSONStore.load([QPAlias].self, key: QPKeys.aliases, fallback: [])
        cached = loaded
        return loaded
    }

    static func save(_ items: [QPAlias]) {
        QPJSONStore.save(items, key: QPKeys.aliases)
        lock.lock()
        cached = items
        lock.unlock()
    }

    static func target(for query: String) -> String? {
        let folded = QPSearch.fold(query)
        return all().first { QPSearch.fold($0.alias) == folded }?.target
    }

    static func aliases(forTarget target: String) -> [String] {
        all().filter { $0.target == target }.map(\.alias)
    }
}

enum QPCustomCommands {
    private static let lock = NSLock()
    private static var cached: [QPCustomCommand]?

    static func all() -> [QPCustomCommand] {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let loaded = QPJSONStore.load([QPCustomCommand].self, key: QPKeys.customCommands, fallback: [])
        cached = loaded
        return loaded
    }

    static func save(_ items: [QPCustomCommand]) {
        QPJSONStore.save(items, key: QPKeys.customCommands)
        lock.lock()
        cached = items
        lock.unlock()
    }

    static func upsert(_ item: QPCustomCommand) {
        var items = all()
        if let idx = items.firstIndex(where: { $0.id == item.id }) {
            items[idx] = item
        } else {
            items.append(item)
        }
        save(items)
    }

    static func delete(id: String) {
        save(all().filter { $0.id != id })
    }
}

enum QPQuicklinks {
    private static let lock = NSLock()
    private static var cached: [QPQuicklink]?

    /// Strict RFC 3986 query-value character set so `&`, `=`, `+`, `#`, and `/`
    /// inside an argument never corrupt URL query parameters.
    private static let queryValueAllowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: "&=+#/?;")
        return set
    }()

    static func all() -> [QPQuicklink] {
        lock.lock()
        defer { lock.unlock() }
        if let cached { return cached }
        let loaded = QPJSONStore.load([QPQuicklink].self, key: QPKeys.quicklinks, fallback: [])
        cached = loaded
        return loaded
    }

    static func save(_ items: [QPQuicklink]) {
        QPJSONStore.save(items, key: QPKeys.quicklinks)
        lock.lock()
        cached = items
        lock.unlock()
    }

    static func upsert(_ item: QPQuicklink) {
        var items = all()
        if let idx = items.firstIndex(where: { $0.id == item.id }) {
            items[idx] = item
        } else {
            items.append(item)
        }
        save(items)
    }

    static func delete(id: String) {
        save(all().filter { $0.id != id })
    }

    static func resolvedURL(_ link: QPQuicklink, argument: String) -> URL? {
        let escaped = argument.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) ?? argument
        let raw = link.destination
            .replacingOccurrences(of: "{query}", with: escaped)
            .replacingOccurrences(of: "{argument}", with: escaped)
        if raw.contains("://") { return URL(string: raw) }
        if raw.hasPrefix("/") { return URL(fileURLWithPath: raw) }
        return URL(string: raw)
    }
}
