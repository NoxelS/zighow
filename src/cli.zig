//! Command-line front end.
//!
//! Phase 1 starts with a skeleton: usage reporting and exit codes only. The
//! commands themselves arrive with the graph builder.

const std = @import("std");

pub const usage =
    \\Usage: zighow <command> [options]
    \\
    \\Commands:
    \\  build   Build knowledge.zhg from the vendored corpus
    \\
    \\Options:
    \\  -h, --help   Print this message and exit
    \\
;

/// The requested action succeeded.
pub const exit_success: u8 = 0;
/// The invocation itself was wrong: no command, or a command we do not know.
pub const exit_usage: u8 = 2;

/// Runs the CLI and returns the process exit code.
pub fn run(allocator: std.mem.Allocator, args: []const []const u8) !u8 {
    var stdout_buffer: [1024]u8 = undefined;
    var stderr_buffer: [1024]u8 = undefined;
    const io = std.Io.Threaded.global_single_threaded.io();
    var stdout: std.Io.File.Writer = .init(.stdout(), io, &stdout_buffer);
    var stderr: std.Io.File.Writer = .init(.stderr(), io, &stderr_buffer);
    defer {
        stdout.interface.flush() catch {};
        stderr.interface.flush() catch {};
    }
    return runWith(allocator, args, &stdout.interface, &stderr.interface);
}

/// `run` with the streams passed in. Tests call this, because a test binary
/// that writes to the real stdout breaks the build runner's protocol.
fn runWith(allocator: std.mem.Allocator, args: []const []const u8, stdout: *std.Io.Writer, stderr: *std.Io.Writer) !u8 {
    _ = allocator;

    if (args.len == 0) {
        try stderr.writeAll(usage);
        return exit_usage;
    }

    const command = args[0];
    if (std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h")) {
        try stdout.writeAll(usage);
        return exit_success;
    }

    try stderr.print("zighow: unknown command '{s}'\n\n", .{command});
    try stderr.writeAll(usage);
    return exit_usage;
}

// Tests below. They drive `runWith` with allocating writers, so `make test`
// stays silent on success.
const testing = std.testing;

test "help exits successfully" {
    var stdout: std.Io.Writer.Allocating = .init(testing.allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(testing.allocator);
    defer stderr.deinit();

    const code = try runWith(testing.allocator, &.{"--help"}, &stdout.writer, &stderr.writer);
    try testing.expectEqual(@as(u8, 0), code);
    try testing.expectEqualStrings("", stderr.written());
    try testing.expectEqualStrings(usage, stdout.written());
}

test "short help flag behaves like --help" {
    var stdout: std.Io.Writer.Allocating = .init(testing.allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(testing.allocator);
    defer stderr.deinit();

    const code = try runWith(testing.allocator, &.{"-h"}, &stdout.writer, &stderr.writer);
    try testing.expectEqual(exit_success, code);
    try testing.expectEqualStrings(usage, stdout.written());
    try testing.expectEqualStrings("", stderr.written());
}

test "unknown command exits with the usage status" {
    var stdout: std.Io.Writer.Allocating = .init(testing.allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(testing.allocator);
    defer stderr.deinit();

    const code = try runWith(testing.allocator, &.{"frobnicate"}, &stdout.writer, &stderr.writer);
    try testing.expectEqual(exit_usage, code);
    try testing.expectEqual(@as(u8, 2), code);
    try testing.expectEqualStrings("", stdout.written());
    try testing.expect(std.mem.indexOf(u8, stderr.written(), "unknown command 'frobnicate'") != null);
    try testing.expect(std.mem.indexOf(u8, stderr.written(), "Usage: zighow") != null);
}

test "no arguments exits with the usage status" {
    var stdout: std.Io.Writer.Allocating = .init(testing.allocator);
    defer stdout.deinit();
    var stderr: std.Io.Writer.Allocating = .init(testing.allocator);
    defer stderr.deinit();

    const code = try runWith(testing.allocator, &.{}, &stdout.writer, &stderr.writer);
    try testing.expectEqual(exit_usage, code);
    try testing.expectEqualStrings("", stdout.written());
    try testing.expectEqualStrings(usage, stderr.written());
}
