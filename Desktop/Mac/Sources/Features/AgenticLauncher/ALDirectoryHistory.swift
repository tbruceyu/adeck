import Foundation

/// AgenticLauncher 的"最近工作目录"历史。
///
/// 记录用户实际在 launcher 里跑过 AI agent 的目录，供命令 / Ask AI 模式下的
/// "Working Directory" 分组做快速切换。语义与 `ALCalculatorHistory` 一致：
/// 持久化到 `UserDefaults`，按 LRU（最近使用置顶）保存，最多 10 条。
enum ALDirectoryHistory {
    private static let key = "AgenticLauncher.dirHistory"
    private static let limit = 10

    /// 记录一次目录使用。空串或已不存在的目录会被跳过；重复目录移到最前（LRU）。
    static func record(_ path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: trimmed, isDirectory: &isDir),
              isDir.boolValue else { return }

        var items = all()
        items.removeAll { $0 == trimmed }
        items.insert(trimmed, at: 0)
        if items.count > limit { items = Array(items.prefix(limit)) }
        UserDefaults.standard.set(items, forKey: key)
    }

    /// 最近使用的目录（最近在前），已过滤掉不再存在的路径。
    static func all() -> [String] {
        let stored = UserDefaults.standard.stringArray(forKey: key) ?? []
        return stored.filter { path in
            var isDir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
        }
    }
}
