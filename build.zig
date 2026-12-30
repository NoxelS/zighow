const std = @import("std");

/// Every Zig source file that owns `test` blocks. Each one becomes its own
/// test executable, because a test build only covers a single root module.
const test_sources = [_][]const u8{
    "src/main.zig",
    "src/cli.zig",
    "src/corpus.zig",
    "src/langref.zig",
    "src/grammar.zig",
    "src/stdlib.zig",
    "src/concepts.zig",
    "src/guidance.zig",
    "src/zigscan/ast.zig",
    "src/zigscan/modules.zig",
    "src/graph.zig",
    "src/index.zig",
    "src/zhg.zig",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const test_filter = b.option([]const u8, "test-filter", "Only run tests whose name contains this substring");
    const filters: []const []const u8 = if (test_filter) |filter| &.{filter} else &.{};
    // Corpus tests normally tolerate extractor diagnostics; with `-Dstrict`
    // the corpus test run also treats any diagnostic as a failure.
    const strict = b.option(bool, "strict", "Make scanner diagnostics fatal in corpus tests") orelse false;
    const build_options = b.addOptions();
    build_options.addOption(bool, "strict_diagnostics", strict);

    // The HTML parser is vendored (see vendor/zhtml/NOTICE) and reached through
    // a `path` dependency, so this build never contacts the network.
    const html_module = b.dependency("html", .{ .target = target, .optimize = optimize }).module("html");
    const imports = [_]std.Build.Module.Import{.{ .name = "html", .module = html_module }};

    // `corpus` and `build_options` are named modules: every file that may be
    // compiled into more than one module graph imports them by name, so a
    // source file never belongs to two modules in the same graph.
    const corpus_module = b.createModule(.{
        .root_source_file = b.path("src/corpus.zig"),
        .target = target,
        .optimize = optimize,
    });
    const build_options_module = build_options.createModule();

    // `src/langref.zig`, `src/grammar.zig`, `src/guidance.zig` (which
    // reaches `langref.zig`), and `src/zhg.zig` (which reaches
    // `grammar.zig`) import `html` and `corpus` by name;
    // `src/zigscan/` modules import `corpus` and `build_options` by name,
    // because relative imports would leave the subdirectory module's root;
    // `src/stdlib.zig` reaches the whole extraction stack and needs every
    // one of them, and so do `src/main.zig` and `src/cli.zig` through it.
    const prose_imports = [_]std.Build.Module.Import{
        .{ .name = "html", .module = html_module },
        .{ .name = "corpus", .module = corpus_module },
    };
    const zigscan_imports = [_]std.Build.Module.Import{
        .{ .name = "corpus", .module = corpus_module },
        .{ .name = "build_options", .module = build_options_module },
    };
    const stdlib_imports = [_]std.Build.Module.Import{
        .{ .name = "html", .module = html_module },
        .{ .name = "corpus", .module = corpus_module },
        .{ .name = "build_options", .module = build_options_module },
    };

    const exe = b.addExecutable(.{
        .name = "zighow",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            // `main.zig` reaches the extraction stack through `cli.zig` and
            // `pipeline.zig`, so the executable needs every named import the
            // stdlib test module gets.
            .imports = &stdlib_imports,
        }),
    });
    b.installArtifact(exe);

    const test_step = b.step("test", "Run unit and corpus tests");
    for (test_sources) |source| {
        const module_imports: []const std.Build.Module.Import =
            if (std.mem.startsWith(u8, source, "src/zigscan/"))
                zigscan_imports[0..]
            else if (std.mem.eql(u8, source, "src/stdlib.zig") or
            std.mem.eql(u8, source, "src/cli.zig") or
            std.mem.eql(u8, source, "src/main.zig"))
                // `cli.zig` and `main.zig` reach the whole extraction stack
                // through `pipeline.zig`/`stdlib.zig`, so they need the same
                // named imports the stdlib test module gets.
                stdlib_imports[0..]
            else if (std.mem.eql(u8, source, "src/langref.zig") or
            std.mem.eql(u8, source, "src/grammar.zig") or
            std.mem.eql(u8, source, "src/guidance.zig") or
            std.mem.eql(u8, source, "src/zhg.zig"))
                prose_imports[0..]
            else
                imports[0..];
        const tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(source),
                .target = target,
                .optimize = optimize,
                .imports = module_imports,
            }),
            .filters = filters,
        });
        const run_tests = b.addRunArtifact(tests);
        test_step.dependOn(&run_tests.step);
    }
}
