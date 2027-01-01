//! AgenticLauncher 的持久化路径与配置管理。
//!
//! 所有数据（清单、SQLite、剪贴板图片）都放到平台特定的应用支持目录下：
//!   - macOS: `~/Library/Application Support/<bundle_id>/agentic-launcher/`
//!     （bundle_id 由 build_config.bundle_id 决定，当前是 `dev.adeck.mac`）
//!   - 其他平台: `$XDG_CONFIG_HOME/ghostty/agentic-launcher/`

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const internal_os = @import("../os/main.zig");

const subdir_name = "agentic-launcher";

/// 返回 AgenticLauncher 的根目录（不保证存在，需要调用者按需 mkdir）。
/// 调用者负责释放返回的字节。
pub fn rootDir(alloc: Allocator) ![]const u8 {
    if (builtin.target.os.tag.isDarwin()) {
        // internal_os.macos.appSupportDir 已经把 build_config.bundle_id
        // 前缀拼好（当前 = "dev.adeck.mac"），我们再拼一个子目录
        // `agentic-launcher/`。
        return try internal_os.macos.appSupportDir(alloc, subdir_name);
    }
    return try internal_os.xdg.config(alloc, .{ .subdir = "ghostty/" ++ subdir_name });
}

/// 返回一个具体文件在 rootDir 下的绝对路径。
pub fn pathIn(alloc: Allocator, filename: []const u8) ![]const u8 {
    const root = try rootDir(alloc);
    defer alloc.free(root);
    return try std.fs.path.join(alloc, &.{ root, filename });
}

test "rootDir 返回非空路径" {
    const testing = std.testing;
    const path = try rootDir(testing.allocator);
    defer testing.allocator.free(path);
    try testing.expect(path.len > 0);
}
