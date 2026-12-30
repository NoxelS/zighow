//! Entry point: turns the process environment into a call to the CLI.

const std = @import("std");
const cli = @import("cli.zig");
const html = @import("html");

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    const code = cli.run(arena, try arguments(arena, argv)) catch |err| {
        std.log.err("zighow: {s}", .{@errorName(err)});
        std.process.exit(1);
    };
    std.process.exit(code);
}

/// `argv[0]` is the program name, which the CLI itself never inspects.
fn arguments(allocator: std.mem.Allocator, argv: []const [:0]const u8) ![]const []const u8 {
    if (argv.len <= 1) return &.{};
    const args = try allocator.alloc([]const u8, argv.len - 1);
    for (1..argv.len) |i| args[i - 1] = argv[i];
    return args;
}

test "vendored zhtml module is importable" {
    // The parser itself is exercised by the langref extraction tests in later
    // tasks; this only proves the vendored path dependency resolves.
    try std.testing.expect(@sizeOf(html.StreamingParser) > 0);
}
