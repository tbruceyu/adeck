//! AgenticLauncher 剪贴板哈希。
//!
//! 用于剪贴板 dedup 的 u64 哈希键。用 Zig std 内置的 Wyhash：
//!   * 用途仅限本机数据库内部去重键，**不需要**跨版本或跨实现兼容。
//!   * Wyhash 是 std 标准库，跟随 Zig 一起维护，无第三方依赖。

const std = @import("std");

pub fn hash(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0, bytes);
}

test "同输入 -> 同哈希" {
    try std.testing.expectEqual(hash("hello"), hash("hello"));
}
test "不同输入 -> 不同哈希（大概率）" {
    try std.testing.expect(hash("hello") != hash("Hello"));
}
