//! AgenticLauncher 核心命名空间。
//!
//! AgenticLauncher 是一个 Spotlight 风格的浮动启动器：应用搜索、剪贴板历史、
//! 片段扩展、AI 命令四大功能。macOS 端 (`macos/Sources/Features/AgenticLauncher/`)
//! 通过 `include/ghostty.h` 里的 `al_*` C 符号调用这里的实现。
//!
//! 所有跨 FFI 边界的结构化数据都以 UTF-8 JSON 字符串来回传递；结构本身在 Zig 侧
//! 使用普通 struct，只在 `CAPI.zig` 里做 JSON 序列化。
//!
//! 状态存放在进程级单例（见 `Store.zig`），使用 `global.state.alloc` 作为默认分配器，
//! 与 Ghostty 主进程共享同一个 allocator。

pub const CAPI = @import("CAPI.zig");
pub const Store = @import("Store.zig");
pub const Config = @import("Config.zig");
pub const Ranking = @import("Ranking.zig");
pub const Commands = @import("Commands.zig");
pub const Search = @import("Search.zig");
pub const Snippets = @import("Snippets.zig");
pub const AiCommands = @import("AiCommands.zig");
pub const Discovery = @import("Discovery.zig");
pub const Clipboard = @import("Clipboard.zig");

test {
    _ = CAPI;
    _ = Store;
    _ = Config;
    _ = Ranking;
    _ = Commands;
    _ = Search;
    _ = Snippets;
    _ = AiCommands;
    _ = Discovery;
    _ = Clipboard;
}
