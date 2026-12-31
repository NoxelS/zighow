const std = @import("std");

const IntLen = enum {
    u16,
    u32,
    u64,
    usize,
};

/// Trimmed copy of the upstream `html` build script. `zighow` consumes this
/// package as a library through a `path` dependency, so only the module and
/// its `config` option module are declared here: no examples, benchmarks,
/// tools, or external conformance pipelines.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // Integer width used for document spans and node indexes. Upstream default.
    const intlen = b.option(IntLen, "intlen", "Integer width used for document spans and node indexes") orelse .u32;

    const config_options = b.addOptions();
    config_options.addOption(IntLen, "intlen", intlen);

    const mod = b.addModule("html", .{
        .root_source_file = b.path("root.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addOptions("config", config_options);
}
