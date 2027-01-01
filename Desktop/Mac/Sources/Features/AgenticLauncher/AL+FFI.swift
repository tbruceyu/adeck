import AppKit
import GhosttyKit

/// AgenticLauncher 的 C ABI（`al_*` 系列）薄封装。
///
/// 所有从 Zig 侧返回的 `const char*` 都由 Zig 全局 allocator 分配，Swift 必须
/// 通过 `al_free_string` 归还。为避免调用点反复出错，这里提供工具方法：
///   * `AL.stringResult(...)`：把 `?[*:0]const u8` 拉成 Swift `String?` 并释放。
///   * `AL.jsonArrayResult(...)`：更进一步做 JSON 解码。
///
/// 阶段 1：只暴露必要的桥接工具 + 一小组占位 API 调用。真正的 View Model 会
/// 在阶段 2 引入并聚合全部功能。
enum AL {
    /// 拷贝一份 Swift String 并释放 Zig 侧分配的 buffer。
    @inline(__always)
    static func consumeString(_ cStr: UnsafeMutablePointer<CChar>?) -> String? {
        guard let cStr else { return nil }
        let str = String(cString: cStr)
        al_free_string(cStr)
        return str
    }

    /// 消耗一个返回 JSON 数组字符串的 al_* 函数，返回 `[[String: Any]]`。
    static func consumeJSONArray(_ cStr: UnsafeMutablePointer<CChar>?) -> [[String: Any]] {
        guard let raw = consumeString(cStr),
              let data = raw.data(using: .utf8),
              let parsed = try? JSONSerialization.jsonObject(with: data),
              let arr = parsed as? [[String: Any]]
        else { return [] }
        return arr
    }

    // ------------------------------------------------------------------
    // 阶段 2：apps / search / ranking 的 Swift 封装。
    // ------------------------------------------------------------------

    /// 触发一次 App 扫描（会阻塞当前线程，通常放在 Task.detached 里）。
    /// 返回本次扫描到的条数。
    @discardableResult
    static func discoverApps(storeIcons: Bool = false) -> Int {
        let arr = consumeJSONArray(UnsafeMutablePointer(mutating: al_discover_apps(storeIcons)))
        return arr.count
    }

    /// 触发一次 App 扫描，并返回全部 ALSearchResult。
    static func discoverAppsList(storeIcons: Bool = false) -> [ALSearchResult] {
        let arr = consumeJSONArray(UnsafeMutablePointer(mutating: al_discover_apps(storeIcons)))
        return arr.compactMap(ALSearchResult.init(json:))
    }

    /// 对当前索引执行 fuzzy 搜索。
    static func searchApps(_ query: String) -> [ALSearchResult] {
        query.withCString { qPtr in
            let arr = consumeJSONArray(UnsafeMutablePointer(mutating: al_search_apps(qPtr)))
            return arr.compactMap(ALSearchResult.init(json:))
        }
    }

    /// 拿到 frecency 分数排名前 N 的 app。
    static func topApps(limit: UInt64) -> [ALSearchResult] {
        let arr = consumeJSONArray(UnsafeMutablePointer(mutating: al_get_top_apps(limit)))
        return arr.compactMap(ALSearchResult.init(json:))
    }

    /// 记录一次使用（回车启动前调用），返回新的 frecency 分数。
    @discardableResult
    static func incrementRanking(_ key: String) -> Int32 {
        key.withCString { al_increment_ranking($0) }
    }

    /// 读取一个 key 的当前 frecency 分数。
    static func ranking(_ key: String) -> Int32 {
        key.withCString { al_get_ranking($0) }
    }

    // ------------------------------------------------------------------
    // 命令补全（launcher + 终端 autosuggestion 共用同一个 Zig 引擎）。
    // ------------------------------------------------------------------

    /// 一条命令补全建议。
    struct CommandSuggestion {
        let command: String
        /// "history"（历史）或 "path"（PATH/builtins）。
        let source: String
    }

    /// 对给定 prefix 返回最多 `limit` 条补全（history 优先，再 PATH）。
    static func commandsSuggest(_ prefix: String, limit: UInt64 = 10) -> [CommandSuggestion] {
        let arr = prefix.withCString { pPtr in
            consumeJSONArray(UnsafeMutablePointer(mutating: al_commands_suggest(pPtr, limit)))
        }
        var seen = Set<String>()
        return arr.compactMap { j in
            guard let raw = j["command"] as? String else { return nil }
            let command = ALCommandText.normalized(raw)
            guard !command.isEmpty, seen.insert(command).inserted else { return nil }
            return CommandSuggestion(command: command, source: (j["source"] as? String) ?? "path")
        }
    }

    private static let historyCacheLock = NSLock()
    private static var cachedFullHistory: [String]?
    private static var cachedFullHistoryAt: Date = .distantPast
    private static let fullHistoryCacheTTL: TimeInterval = 10

    /// Search recorded and imported shell history without command catalog entries.
    static func commandsHistory(_ query: String, limit: UInt64 = 100) -> [String] {
        if query.isEmpty && limit == 1_000 {
            historyCacheLock.lock()
            if let cached = cachedFullHistory,
               Date().timeIntervalSince(cachedFullHistoryAt) < fullHistoryCacheTTL {
                historyCacheLock.unlock()
                return cached
            }
            historyCacheLock.unlock()
        }
        let arr = query.withCString { qPtr in
            consumeJSONArray(UnsafeMutablePointer(mutating: al_commands_history(qPtr, limit)))
        }
        var seen = Set<String>()
        let results = arr.compactMap { record -> String? in
            guard let raw = record["command"] as? String else { return nil }
            let command = ALCommandText.normalized(raw)
            guard !command.isEmpty, seen.insert(command).inserted else { return nil }
            return command
        }
        if query.isEmpty && limit == 1_000 {
            historyCacheLock.lock()
            cachedFullHistory = results
            cachedFullHistoryAt = Date()
            historyCacheLock.unlock()
        }
        return results
    }

    /// Invalidate the cached full-history snapshot so the next query reflects
    /// commands recently executed in live terminal tabs.
    static func invalidateCommandHistoryCache() {
        historyCacheLock.lock()
        cachedFullHistory = nil
        historyCacheLock.unlock()
    }

    /// Record command execution in the shared LRU history.
    @discardableResult
    static func commandRecord(_ cmd: String) -> Int32 {
        invalidateCommandHistoryCache()
        return ALCommandText.normalized(cmd).withCString { al_command_record($0) }
    }

    /// Warm the shared command engine (PATH scan + shell history parse) from a background task.
    static func commandsWarm() {
        al_commands_warm()
    }

    /// Synchronously flush any buffered command-history updates to disk.
    static func commandsFlush() {
        al_commands_flush()
    }

    // ------------------------------------------------------------------
    // 阶段 3：clipboard。
    // ------------------------------------------------------------------

    @discardableResult
    static func clipboardInit(maxText: UInt64, maxImage: UInt64) -> Int32 {
        al_clipboard_init(maxText, maxImage)
    }

    @discardableResult
    static func clipboardInsertText(_ text: String, source: String?) -> Int64 {
        text.withCString { tPtr in
            if let source {
                return source.withCString { sPtr in al_clipboard_insert_text(tPtr, sPtr) }
            }
            return al_clipboard_insert_text(tPtr, nil)
        }
    }

    @discardableResult
    static func clipboardInsertFile(_ path: String, source: String?) -> Int64 {
        path.withCString { pPtr in
            if let source {
                return source.withCString { sPtr in al_clipboard_insert_file(pPtr, sPtr) }
            }
            return al_clipboard_insert_file(pPtr, nil)
        }
    }

    @discardableResult
    static func clipboardInsertImagePNG(_ data: Data, size: CGSize, source: String?) -> Int64 {
        data.withUnsafeBytes { raw -> Int64 in
            let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            let call: (UnsafePointer<CChar>?) -> Int64 = { sPtr in
                al_clipboard_insert_image(base,
                                          UInt64(data.count),
                                          UInt32(size.width),
                                          UInt32(size.height),
                                          sPtr)
            }
            if let source {
                return source.withCString { call($0) }
            }
            return call(nil)
        }
    }

    /// Return recent clipboard items with pagination.
    static func clipboardRecent(limit: UInt64, offset: UInt64 = 0) -> [[String: Any]] {
        consumeJSONArray(UnsafeMutablePointer(mutating: al_clipboard_get_recent_paged(limit, offset)))
    }

    static func clipboardSearch(_ query: String, limit: UInt64 = 50, offset: UInt64 = 0) -> [[String: Any]] {
        query.withCString { qPtr in
            consumeJSONArray(UnsafeMutablePointer(mutating: al_clipboard_search_paged(qPtr, limit, offset)))
        }
    }

    @discardableResult
    static func clipboardDelete(id: Int64) -> Bool {
        al_clipboard_delete(id) == 0
    }

    @discardableResult
    static func clipboardClear() -> Bool {
        al_clipboard_clear() == 0
    }

    static func clipboardImageDirectory() -> String? {
        consumeString(UnsafeMutablePointer(mutating: al_clipboard_image_dir()))
    }

    // ------------------------------------------------------------------
    // 阶段 4/5 补：snippets / ai commands 的读取 + 面板 UI 用。
    // ------------------------------------------------------------------

    /// 读取全部 snippets（JSON 数组）。
    static func loadSnippets() -> [[String: Any]] {
        consumeJSONArray(UnsafeMutablePointer(mutating: al_snippets_load()))
    }

    /// Replace the snippet store. `items` must include id/name/keyword/expansion.
    @discardableResult
    static func saveSnippets(_ items: [[String: String]]) -> Bool {
        guard let data = try? JSONSerialization.data(withJSONObject: items, options: []),
              let raw = String(data: data, encoding: .utf8)
        else { return false }
        return raw.withCString { al_snippets_save($0) } == 0
    }

    /// 读取全部 AI 命令（JSON 数组）。
    static func loadAICommands() -> [[String: Any]] {
        consumeJSONArray(UnsafeMutablePointer(mutating: al_ai_commands_load()))
    }

}

/// App 图标缓存。走系统 `NSWorkspace.icon(forFile:)` 拿到 `NSImage`，
/// 按路径 memoize 到 `NSCache` 里；面板每次刷新不再重复读取。
final class ALAppIconCache {
    static let shared = ALAppIconCache()

    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 200
        return c
    }()

    /// 拿到一个 26pt 大小的 NSImage。找不到就返回 nil，让上层退回 SF Symbol。
    func icon(forPath path: String) -> NSImage? {
        if let hit = cache.object(forKey: path as NSString) { return hit }
        let raw = NSWorkspace.shared.icon(forFile: path)
        if raw.size.width <= 0 { return nil }
        // 归一化到 UI 用尺寸；.size 只影响绘制尺寸，不产生 bitmap 拷贝。
        raw.size = NSSize(width: 26, height: 26)
        cache.setObject(raw, forKey: path as NSString)
        return raw
    }
}

/// App 显示名解析：跟 Raycast/Spotlight 保持一致的三级回退。
///
///   1. `NSBundle.localizedInfoDictionary["CFBundleDisplayName"]`
///   2. `NSBundle.infoDictionary["CFBundleDisplayName"]`
///   3. `NSBundle.infoDictionary["CFBundleName"]`
///   4. 目录 basename 去掉 `.app` 后缀（Zig 端已经给的名字）。
///
/// 例：飞书国内版目录是 `Lark.app`，Info.plist 里
/// `CFBundleDisplayName = Feishu`，因此显示为 “Feishu” 而不是 “Lark”。
///
/// 结果按路径 memoize，避免面板每次刷新都反复走 NSBundle。
final class ALAppNameCache {
    static let shared = ALAppNameCache()

    private final class SearchAliases: NSObject {
        let values: [String]

        init(_ values: [String]) {
            self.values = values
        }
    }

    private let cache: NSCache<NSString, NSString> = {
        let c = NSCache<NSString, NSString>()
        c.countLimit = 500
        return c
    }()

    private let searchAliasCache: NSCache<NSString, SearchAliases> = {
        let c = NSCache<NSString, SearchAliases>()
        c.countLimit = 500
        return c
    }()

    func displayName(forPath path: String, fallback: String) -> String {
        if let hit = cache.object(forKey: path as NSString) { return hit as String }
        let resolved = resolve(path: path) ?? fallback
        cache.setObject(resolved as NSString, forKey: path as NSString)
        return resolved
    }

    /// Returns directory, bundle-display, and transliterated search names.
    /// Results are cached by app path because transliteration is too expensive
    /// to repeat for every keystroke across the complete application index.
    func searchAliases(forPath path: String, fallback: String, searchName: String) -> [String] {
        if let hit = searchAliasCache.object(forKey: path as NSString) {
            return hit.values
        }

        let names = [displayName(forPath: path, fallback: fallback), fallback, searchName]
        var aliases: [String] = []
        var seen: Set<String> = []
        func append(_ value: String) {
            guard !value.isEmpty, seen.insert(value).inserted else { return }
            aliases.append(value)
        }

        for name in names {
            append(name)
            for alias in QPSearch.transliteratedAliases(name) {
                append(alias)
            }
        }

        searchAliasCache.setObject(SearchAliases(aliases), forKey: path as NSString)
        return aliases
    }

    private func resolve(path: String) -> String? {
        guard let bundle = Bundle(url: URL(fileURLWithPath: path)) else { return nil }
        // 优先 localizedInfoDictionary（按当前 UI 语言解析出的 InfoPlist.strings）。
        if let name = bundle.localizedInfoDictionary?["CFBundleDisplayName"] as? String, !name.isEmpty {
            return name
        }
        if let name = bundle.infoDictionary?["CFBundleDisplayName"] as? String, !name.isEmpty {
            return name
        }
        if let name = bundle.infoDictionary?["CFBundleName"] as? String, !name.isEmpty {
            return name
        }
        return nil
    }
}
