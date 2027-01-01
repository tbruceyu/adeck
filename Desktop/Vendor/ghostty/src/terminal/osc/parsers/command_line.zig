const std = @import("std");

const Parser = @import("../../osc.zig").Parser;
const Command = @import("../../osc.zig").Command;

/// Parse OSC 633;E (VSCode shell integration "command line" report).
///
/// The trailing payload is "<subcommand>;<text>". We only handle subcommand
/// "E", whose text is the full command line the user is about to run. The
/// command text may itself contain ';' characters, so we only split on the
/// first ';'. Other 633 subcommands (A/B/C/D/P/...) are ignored.
pub fn parse(parser: *Parser, _: ?u8) ?*Command {
    const cap = if (parser.capture) |*c| c else {
        parser.state = .invalid;
        return null;
    };

    const data = cap.trailing();
    // We need at least the "E;" subcommand prefix.
    if (data.len < 2 or data[0] != 'E' or data[1] != ';') {
        parser.state = .invalid;
        return null;
    }

    // Null-terminate so we can return a sentinel slice. The value is
    // everything after "E;".
    cap.writer.writeByte(0) catch {
        parser.state = .invalid;
        return null;
    };
    const full = cap.trailing();
    parser.command = .{
        .command_line = .{
            .value = full[2 .. full.len - 1 :0],
        },
    };
    return &parser.command;
}

test "OSC 633;E: command line" {
    const testing = std.testing;

    var p: Parser = .init(testing.allocator);
    defer p.deinit();

    const input = "633;E;ls -la";
    for (input) |ch| p.next(ch);

    const cmd = p.end(null).?.*;
    try testing.expect(cmd == .command_line);
    try testing.expectEqualStrings("ls -la", cmd.command_line.value);
}

test "OSC 633;E: command line with semicolons" {
    const testing = std.testing;

    var p: Parser = .init(testing.allocator);
    defer p.deinit();

    const input = "633;E;echo a; echo b";
    for (input) |ch| p.next(ch);

    const cmd = p.end(null).?.*;
    try testing.expect(cmd == .command_line);
    try testing.expectEqualStrings("echo a; echo b", cmd.command_line.value);
}

test "OSC 633;E: empty command" {
    const testing = std.testing;

    var p: Parser = .init(testing.allocator);
    defer p.deinit();

    const input = "633;E;";
    for (input) |ch| p.next(ch);

    const cmd = p.end(null).?.*;
    try testing.expect(cmd == .command_line);
    try testing.expectEqualStrings("", cmd.command_line.value);
}

test "OSC 633: ignores other subcommands" {
    const testing = std.testing;

    var p: Parser = .init(testing.allocator);
    defer p.deinit();

    const input = "633;C";
    for (input) |ch| p.next(ch);

    try testing.expect(p.end(null) == null);
}
