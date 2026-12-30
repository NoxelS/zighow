const std = @import("std");

/// Every Zig source file that owns `test` blocks. Each one becomes its own
/// test executable, because a test build only covers a single root module.
const test_sources = [_][]const u8{
    "src/main.zig",
    "src/cli.zig",
    "src/corpus.zig",
    "src/langref.zig",
    "src/grammar.zig",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const test_filter = b.option([]const u8, "test-filter", "Only run tests whose name contains this substring");
    const filters: []const []const u8 = if (test_filter) |filter| &.{filter} else &.{};

    // The HTML parser is vendored (see vendor/zhtml/NOTICE) and reached through
    // a `path` dependency, so this build never contacts the network.
    const html_module = b.dependency("html", .{ .target = target, .optimize = optimize }).module("html");
    const imports = [_]std.Build.Module.Import{.{ .name = "html", .module = html_module }};

    const exe = b.addExecutable(.{
        .name = "zighow",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &imports,
        }),
    });
    b.installArtifact(exe);

    const test_step = b.step("test", "Run unit and corpus tests");
    for (test_sources) |source| {
        const tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(source),
                .target = target,
                .optimize = optimize,
                .imports = &imports,
            }),
            .filters = filters,
        });
        const run_tests = b.addRunArtifact(tests);
        test_step.dependOn(&run_tests.step);
    }
}
