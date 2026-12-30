//! Command-line front end.
//!
//! Three commands, all offline: `build` assembles the knowledge graph from
//! the vendored corpus (see `pipeline.zig`), `inspect` validates a `.zhg`
//! artifact and prints its census, and `export` writes an artifact as JSON
//! Lines. Argument problems exit with `exit_usage`; runtime failures print
//! a message and exit with `exit_failure`.

const std = @import("std");
const graph = @import("graph.zig");
const pipeline = @import("pipeline.zig");
const report = @import("report.zig");
const zhg = @import("zhg.zig");

pub const usage =
    \\Usage: zighow <command> [options]
    \\
    \\Commands:
    \\  build    [--corpus DIR] --out PATH [--json-report] [--jsonl] [--strict]
    \\           Build a ZHG1 knowledge graph from the vendored corpus
    \\  inspect  [--top N] ARTIFACT
    \\           Validate an artifact and print counts, diagnostics, top modules
    \\  export   [--out PATH] ARTIFACT
    \\           Write an artifact as JSON Lines
    \\
    \\Build options:
    \\  --corpus DIR   Corpus directory (default: vendor/zig-0.17.1)
    \\  --out PATH     Artifact path (required)
    \\  --json-report  Write a JSON report next to the artifact
    \\  --jsonl        Write a JSONL export next to the artifact
    \\  --strict       Fail before writing when any diagnostic is reported
    \\
    \\Inspect options:
    \\  --top N        Print the top N modules by contained symbols (default: 10)
    \\
    \\Export options:
    \\  --out PATH     Write the JSONL to PATH instead of stdout
    \\
    \\Options:
    \\  -h, --help   Print this message and exit
    \\
;

/// The requested action succeeded.
pub const exit_success: u8 = 0;
/// The action ran but failed: a bad corpus, a corrupt artifact, or I/O.
pub const exit_failure: u8 = 1;
/// The invocation itself was wrong: no command, a command we do not know,
/// or bad options for a known command.
pub const exit_usage: u8 = 2;

/// The corpus the `make graph` flow pins, used when `--corpus` is omitted.
pub const default_corpus_dir = "vendor/zig-0.17.1";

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
    if (args.len == 0) {
        try stderr.writeAll(usage);
        return exit_usage;
    }

    const command = args[0];
    if (std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h")) {
        try stdout.writeAll(usage);
        return exit_success;
    }

    if (std.mem.eql(u8, command, "build")) {
        return runBuild(allocator, args[1..], stdout, stderr) catch |err| {
            try stderr.print("zighow: build failed: {s}\n", .{@errorName(err)});
            return exit_failure;
        };
    }
    if (std.mem.eql(u8, command, "inspect")) {
        return runInspect(allocator, args[1..], stdout, stderr) catch |err| {
            try stderr.print("zighow: inspect failed: {s}\n", .{@errorName(err)});
            return exit_failure;
        };
    }
    if (std.mem.eql(u8, command, "export")) {
        return runExport(allocator, args[1..], stdout, stderr) catch |err| {
            try stderr.print("zighow: export failed: {s}\n", .{@errorName(err)});
            return exit_failure;
        };
    }

    try stderr.print("zighow: unknown command '{s}'\n\n", .{command});
    try stderr.writeAll(usage);
    return exit_usage;
}

// ---------------------------------------------------------------------------
// build
// ---------------------------------------------------------------------------

/// A command reported a usage problem itself; the caller stops with
/// `exit_usage` because the message was already printed. `WriteFailed`
/// rides along because the message itself goes to stderr.
const OptionError = error{ Usage, WriteFailed };

/// Consumes `name value` after the caller confirmed `args[i]` is `name`.
/// A value that looks like another option (`--...`) is rejected, so
/// `--out --strict` can never smuggle a flag in as a path. On success the
/// index is advanced past both words.
fn optionValue(
    args: []const []const u8,
    i: *usize,
    name: []const u8,
    command: []const u8,
    stderr: *std.Io.Writer,
) OptionError![]const u8 {
    if (i.* + 1 >= args.len or std.mem.startsWith(u8, args[i.* + 1], "--")) {
        try stderr.print("zighow: {s}: {s} requires a value\n\n", .{ command, name });
        try stderr.writeAll(usage);
        return error.Usage;
    }
    i.* += 2;
    return args[i.* - 1];
}

fn runBuild(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    var opts = pipeline.BuildOptions{ .out_path = undefined, .corpus_dir = default_corpus_dir };
    var have_out = false;

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--corpus") or std.mem.eql(u8, arg, "--out")) {
            const value = optionValue(args, &i, arg, "build", stderr) catch return exit_usage;
            if (std.mem.eql(u8, arg, "--corpus")) {
                opts.corpus_dir = value;
            } else {
                opts.out_path = value;
                have_out = true;
            }
        } else if (std.mem.eql(u8, arg, "--json-report")) {
            opts.json_report = true;
            i += 1;
        } else if (std.mem.eql(u8, arg, "--jsonl")) {
            opts.export_jsonl = true;
            i += 1;
        } else if (std.mem.eql(u8, arg, "--strict")) {
            opts.strict = true;
            i += 1;
        } else {
            try stderr.print("zighow: build: unknown option '{s}'\n\n", .{arg});
            try stderr.writeAll(usage);
            return exit_usage;
        }
    }

    if (!have_out) {
        try stderr.writeAll("zighow: build: --out PATH is required\n\n");
        try stderr.writeAll(usage);
        return exit_usage;
    }

    const summary = try pipeline.build(allocator, opts);

    try stdout.print("built {s} ({d} bytes)\n", .{ opts.out_path, summary.artifact_bytes });
    try stdout.print(
        \\nodes: {d}  edges: {d}
        \\declarations: {d}  examples: {d}  exclusions: {d}  unresolved: {d}
        \\diagnostics: {d}
        \\
    , .{
        summary.nodes,
        summary.edges,
        summary.declarations,
        summary.examples,
        summary.exclusions,
        summary.unresolved,
        summary.diagnostics,
    });
    if (summary.report_bytes) |bytes| {
        const path = try pipeline.companionPath(allocator, opts.out_path, ".json");
        defer allocator.free(path);
        try stdout.print("wrote {s} (report, {d} bytes)\n", .{ path, bytes });
    }
    if (summary.jsonl_bytes) |bytes| {
        const path = try pipeline.companionPath(allocator, opts.out_path, ".jsonl");
        defer allocator.free(path);
        try stdout.print("wrote {s} (jsonl, {d} bytes)\n", .{ path, bytes });
    }
    return exit_success;
}

// ---------------------------------------------------------------------------
// inspect
// ---------------------------------------------------------------------------

fn runInspect(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    var path: ?[]const u8 = null;
    var top: usize = 10;

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--top")) {
            const value = optionValue(args, &i, arg, "inspect", stderr) catch return exit_usage;
            top = std.fmt.parseInt(usize, value, 10) catch {
                try stderr.print("zighow: inspect: --top expects a number, got '{s}'\n", .{value});
                return exit_usage;
            };
        } else if (std.mem.startsWith(u8, arg, "--")) {
            try stderr.print("zighow: inspect: unknown option '{s}'\n\n", .{arg});
            try stderr.writeAll(usage);
            return exit_usage;
        } else {
            if (path != null) {
                try stderr.print("zighow: inspect: unexpected argument '{s}'\n\n", .{arg});
                try stderr.writeAll(usage);
                return exit_usage;
            }
            path = arg;
            i += 1;
        }
    }

    const artifact_path = path orelse {
        try stderr.writeAll("zighow: inspect: an artifact path is required\n\n");
        try stderr.writeAll(usage);
        return exit_usage;
    };

    const io = std.Io.Threaded.global_single_threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, artifact_path, allocator, .unlimited);
    defer allocator.free(bytes);

    // `validate` first so a corrupt header fails with the format error
    // itself; `decode` re-checks everything and rebuilds the graph.
    const header = try zhg.validate(bytes);
    var decoded = try zhg.decode(allocator, bytes);
    defer decoded.deinit();
    const g = &decoded.graph;

    try stdout.print("artifact: {s}\n", .{artifact_path});
    try stdout.print("format: {s} (format v{d}), corpus {s}\n", .{ zhg.magic, header.format_version, header.corpus_version });

    try stdout.print("nodes: {d}", .{g.nodes.items.len});
    const node_kind_info = @typeInfo(graph.NodeKind).@"enum";
    var kind_counts = std.mem.zeroes([node_kind_info.field_names.len]usize);
    for (g.nodes.items) |node| kind_counts[@backingInt(node.kind)] += 1;
    inline for (node_kind_info.field_names, 0..) |name, k| {
        if (kind_counts[k] != 0) try stdout.print("  {s}: {d}", .{ name, kind_counts[k] });
    }
    try stdout.writeAll("\n");
    try stdout.print("edges: {d}\n", .{g.edges.items.len});
    try stdout.print("index terms: {d}  grammar productions: {d}\n", .{ decoded.index.terms.len, decoded.productions.len });
    try stdout.print(
        \\stats: nodes={d} edges={d} declarations={d} examples={d} exclusions={d} unresolved={d}
        \\
    , .{
        decoded.stats.nodes,
        decoded.stats.edges,
        decoded.stats.declarations,
        decoded.stats.examples,
        decoded.stats.exclusions,
        decoded.stats.unresolved,
    });
    try stdout.print("dangling edges: {d}\n", .{g.danglingEdgeCount()});

    // Graph issues travel with the artifact; the extractor's build
    // diagnostics only live in the JSON companion report, so inspect
    // reads that beside the artifact when it is present.
    try stdout.print("graph issues: {d}\n", .{g.issues.items.len});
    for (g.issues.items) |issue| {
        try stdout.print("  [{s}] {s}\n", .{ issue.node_id, issue.message });
    }
    try printBuildDiagnostics(allocator, io, stdout, artifact_path);

    try printTopModules(allocator, stdout, g, top);
    return exit_success;
}

const CompanionReport = struct {
    counts: struct { assembly_diagnostics: u64 },
    assembly_diagnostics: []struct {
        message: []const u8,
        path: ?[]const u8,
        line: ?u64,
    },
};

/// Prints the build diagnostics from the companion `.json` of `artifact_path`
/// when that report exists; a missing report simply means the build ran
/// without `--json-report`, which is not an error.
fn printBuildDiagnostics(
    allocator: std.mem.Allocator,
    io: std.Io,
    stdout: *std.Io.Writer,
    artifact_path: []const u8,
) !void {
    const report_path = try pipeline.companionPath(allocator, artifact_path, ".json");
    defer allocator.free(report_path);
    std.Io.Dir.cwd().access(io, report_path, .{ .read = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };

    const report_bytes = try std.Io.Dir.cwd().readFileAlloc(io, report_path, allocator, .unlimited);
    defer allocator.free(report_bytes);
    var parsed = try std.json.parseFromSlice(
        CompanionReport,
        allocator,
        report_bytes,
        .{ .allocate = .alloc_always, .ignore_unknown_fields = true },
    );
    defer parsed.deinit();

    try stdout.print("build diagnostics: {d}\n", .{parsed.value.counts.assembly_diagnostics});
    for (parsed.value.assembly_diagnostics) |diag| {
        if (diag.path) |path| {
            if (diag.line) |line| {
                try stdout.print("  {s}  ({s}:{d})\n", .{ diag.message, path, line });
            } else {
                try stdout.print("  {s}  ({s})\n", .{ diag.message, path });
            }
        } else {
            try stdout.print("  {s}\n", .{diag.message});
        }
    }
}

const ModuleCount = struct { id: []const u8, count: usize };

fn moduleCountLessThan(_: void, a: ModuleCount, b: ModuleCount) bool {
    if (a.count != b.count) return a.count > b.count;
    return std.mem.order(u8, a.id, b.id) == .lt;
}

/// Prints the modules with the most contained symbols, most first, ties
/// broken by id so the output stays deterministic.
fn printTopModules(
    allocator: std.mem.Allocator,
    stdout: *std.Io.Writer,
    g: *const graph.Graph,
    top: usize,
) !void {
    var counts = std.ArrayList(ModuleCount).empty;
    defer counts.deinit(allocator);
    for (g.nodes.items, 0..) |node, idx| {
        if (node.kind != .module) continue;
        var symbols: usize = 0;
        for (g.edges.items) |edge| {
            if (edge.src != idx or edge.kind != .contains) continue;
            if (g.nodes.items[edge.dst].kind == .symbol) symbols += 1;
        }
        try counts.append(allocator, .{ .id = node.id, .count = symbols });
    }
    std.mem.sort(ModuleCount, counts.items, {}, moduleCountLessThan);

    try stdout.print("top modules by contained symbols:\n", .{});
    const limit = @min(top, counts.items.len);
    for (counts.items[0..limit]) |entry| {
        try stdout.print("  {s}  {d}\n", .{ entry.id, entry.count });
    }
}

// ---------------------------------------------------------------------------
// export
// ---------------------------------------------------------------------------

fn runExport(
    allocator: std.mem.Allocator,
    args: []const []const u8,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) !u8 {
    var path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;

    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--out")) {
            const value = optionValue(args, &i, arg, "export", stderr) catch return exit_usage;
            out_path = value;
        } else if (std.mem.startsWith(u8, arg, "--")) {
            try stderr.print("zighow: export: unknown option '{s}'\n\n", .{arg});
            try stderr.writeAll(usage);
            return exit_usage;
        } else {
            if (path != null) {
                try stderr.print("zighow: export: unexpected argument '{s}'\n\n", .{arg});
                try stderr.writeAll(usage);
                return exit_usage;
            }
            path = arg;
            i += 1;
        }
    }

    const artifact_path = path orelse {
        try stderr.writeAll("zighow: export: an artifact path is required\n\n");
        try stderr.writeAll(usage);
        return exit_usage;
    };

    const io = std.Io.Threaded.global_single_threaded.io();
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, artifact_path, allocator, .unlimited);
    defer allocator.free(bytes);
    var decoded = try zhg.decode(allocator, bytes);
    defer decoded.deinit();

    if (out_path) |dest| {
        var aw = std.Io.Writer.Allocating.init(allocator);
        defer aw.deinit();
        try report.writeJsonl(&aw.writer, &decoded.graph);
        try pipeline.writeAtomic(dest, aw.written());
        try stdout.print("wrote {s} ({d} bytes)\n", .{ dest, aw.written().len });
    } else {
        try report.writeJsonl(stdout, &decoded.graph);
    }
    return exit_success;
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

// ---------------------------------------------------------------------------
// End-to-end CLI tests. Fast cases drive a hand-built mini corpus (the same
// shape `stdlib.zig` uses); one test runs the real pinned corpus end to end,
// as the brief requires.
// ---------------------------------------------------------------------------

const mini_std_zig =
    \\/// The root module.
    \\pub const foo = @import("foo.zig");
    \\
;

const mini_foo_zig =
    \\/// Foo docs.
    \\pub const Bar = struct {
    \\    /// Returns the size.
    \\    pub fn size(self: *Bar) usize {
    \\        return 1;
    \\    }
    \\};
    \\
    \\pub fn helper() usize {
    \\    return 1;
    \\}
    \\
;

const mini_concept_headings = [_][]const u8{
    "Tagged-union",            "union",
    "Errors",                  "try",
    "catch",                   "errdefer",
    "Error-Set-Type",          "Optionals",
    "null",                    "Compile-Time-Parameters",
    "Generic-Data-Structures", "comptime",
    "inline-for",              "Compile-Time-Expressions",
    "defer",
};

fn miniLangref(allocator: std.mem.Allocator, with_grammar: bool) ![]const u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator,
        \\<!doctype html>
        \\<html><body>
        \\<h2 id="A">Alpha</h2>
        \\<p>Prefer explicit names. This body has no marker.</p>
    );
    if (with_grammar) {
        try buf.appendSlice(allocator,
            \\<figure><figcaption class="peg-cap">grammar.peg</figcaption><pre>Root &lt;- Expr
            \\Expr &lt;- 'x'</pre></figure>
            \\<pre>const x = 1;</pre>
        );
    }
    for (mini_concept_headings) |id| {
        const heading = try std.fmt.allocPrint(allocator, "<h2 id=\"{s}\">{s}</h2>", .{ id, id });
        defer allocator.free(heading);
        try buf.appendSlice(allocator, heading);
    }
    try buf.appendSlice(allocator, "</body></html>");
    return buf.toOwnedSlice(allocator);
}

fn sha256Hex(data: []const u8) [std.crypto.hash.sha2.Sha256.digest_length * 2]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Writes manifest, langref, and a tar of the mini std sources into `tmp`,
/// with manifest hashes computed from the same bytes, and returns the corpus
/// dir path (owned).
fn writeCorpusFixture(tmp: testing.TmpDir, with_grammar: bool) ![]const u8 {
    const io = testing.io;
    const langref_html = try miniLangref(testing.allocator, with_grammar);
    defer testing.allocator.free(langref_html);

    var aw = std.Io.Writer.Allocating.init(testing.allocator);
    defer aw.deinit();
    var tar_writer = std.tar.Writer{ .underlying_writer = &aw.writer };
    try tar_writer.writeFileBytes("std/std.zig", mini_std_zig, .{});
    try tar_writer.writeFileBytes("std/foo.zig", mini_foo_zig, .{});
    const tar_bytes = try aw.toOwnedSlice();
    defer testing.allocator.free(tar_bytes);

    const langref_hash = sha256Hex(langref_html);
    const tar_hash = sha256Hex(tar_bytes);
    var manifest_buffer: [1024]u8 = undefined;
    const manifest = try std.fmt.bufPrint(
        &manifest_buffer,
        \\{{
        \\  "version": "0.17.1",
        \\  "files": [
        \\    {{"path": "langref.html", "url": "https://example.invalid/langref", "bytes": {d}, "sha256": "{s}"}},
        \\    {{"path": "sources.tar", "url": "https://example.invalid/std", "bytes": {d}, "sha256": "{s}"}}
        \\  ],
        \\  "counts": {{"headings": 0, "pre_blocks": 0, "grammar_rules": 0, "std_files": 0, "std_bytes": 0}}
        \\}}
    ,
        .{ langref_html.len, &langref_hash, tar_bytes.len, &tar_hash },
    );

    try tmp.dir.writeFile(io, .{ .sub_path = "manifest.json", .data = manifest });
    try tmp.dir.writeFile(io, .{ .sub_path = "langref.html", .data = langref_html });
    try tmp.dir.writeFile(io, .{ .sub_path = "sources.tar", .data = tar_bytes });

    return std.fs.path.join(testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
}

fn readFileOwned(path: []const u8) ![]u8 {
    const io = testing.io;
    return std.Io.Dir.cwd().readFileAlloc(io, path, testing.allocator, .unlimited);
}

const RunResult = struct { code: u8, stdout: []const u8, stderr: []const u8 };

fn runCli(args: []const []const u8) !RunResult {
    var out = std.Io.Writer.Allocating.init(testing.allocator);
    errdefer out.deinit();
    var err = std.Io.Writer.Allocating.init(testing.allocator);
    errdefer err.deinit();
    const code = try runWith(testing.allocator, args, &out.writer, &err.writer);
    return .{ .code = code, .stdout = try out.toOwnedSlice(), .stderr = try err.toOwnedSlice() };
}

fn freeRunResult(result: RunResult) void {
    testing.allocator.free(result.stdout);
    testing.allocator.free(result.stderr);
}

test "cli build writes a ZHG1 artifact and JSON report" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const corpus_dir = try writeCorpusFixture(tmp, true);
    defer testing.allocator.free(corpus_dir);
    const out_path = try std.fs.path.join(testing.allocator, &.{ corpus_dir, "knowledge.zhg" });
    defer testing.allocator.free(out_path);
    const report_path = try std.fs.path.join(testing.allocator, &.{ corpus_dir, "knowledge.json" });
    defer testing.allocator.free(report_path);

    const result = try runCli(&.{ "build", "--corpus", corpus_dir, "--out", out_path, "--json-report" });
    defer freeRunResult(result);
    try testing.expectEqual(@as(u8, 0), result.code);

    const bytes = try readFileOwned(out_path);
    defer testing.allocator.free(bytes);
    try testing.expect(std.mem.startsWith(u8, bytes, zhg.magic));
    const header = try zhg.validate(bytes);
    try testing.expectEqualStrings("0.17.1", header.corpus_version);

    const report_bytes = try readFileOwned(report_path);
    defer testing.allocator.free(report_bytes);
    try testing.expect(std.mem.indexOf(u8, report_bytes, "\"zighow-report\"") != null);
    try testing.expect(std.mem.indexOf(u8, result.stdout, out_path) != null);
}

test "cli build writes a JSONL export next to the artifact" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const corpus_dir = try writeCorpusFixture(tmp, true);
    defer testing.allocator.free(corpus_dir);
    const out_path = try std.fs.path.join(testing.allocator, &.{ corpus_dir, "knowledge.zhg" });
    defer testing.allocator.free(out_path);
    const jsonl_path = try std.fs.path.join(testing.allocator, &.{ corpus_dir, "knowledge.jsonl" });
    defer testing.allocator.free(jsonl_path);

    const result = try runCli(&.{ "build", "--corpus", corpus_dir, "--out", out_path, "--jsonl" });
    defer freeRunResult(result);
    try testing.expectEqual(@as(u8, 0), result.code);

    const jsonl = try readFileOwned(jsonl_path);
    defer testing.allocator.free(jsonl);
    try testing.expect(std.mem.indexOf(u8, jsonl, "\"type\":\"node\"") != null);
    try testing.expect(std.mem.indexOf(u8, jsonl, "\"type\":\"edge\"") != null);
}

test "cli build is byte-identical across runs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const corpus_dir = try writeCorpusFixture(tmp, true);
    defer testing.allocator.free(corpus_dir);
    const out_a = try std.fs.path.join(testing.allocator, &.{ corpus_dir, "a.zhg" });
    defer testing.allocator.free(out_a);
    const out_b = try std.fs.path.join(testing.allocator, &.{ corpus_dir, "b.zhg" });
    defer testing.allocator.free(out_b);

    for ([_][]const u8{ out_a, out_b }) |out| {
        const result = try runCli(&.{ "build", "--corpus", corpus_dir, "--out", out });
        defer freeRunResult(result);
        try testing.expectEqual(@as(u8, 0), result.code);
    }
    const bytes_a = try readFileOwned(out_a);
    defer testing.allocator.free(bytes_a);
    const bytes_b = try readFileOwned(out_b);
    defer testing.allocator.free(bytes_b);
    try testing.expectEqualSlices(u8, bytes_a, bytes_b);
}

test "cli build --strict aborts before writing when diagnostics exist" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // A langref without a grammar block produces an assembly diagnostic.
    const corpus_dir = try writeCorpusFixture(tmp, false);
    defer testing.allocator.free(corpus_dir);
    const out_path = try std.fs.path.join(testing.allocator, &.{ corpus_dir, "knowledge.zhg" });
    defer testing.allocator.free(out_path);

    const result = try runCli(&.{ "build", "--corpus", corpus_dir, "--out", out_path, "--strict" });
    defer freeRunResult(result);
    try testing.expectEqual(@as(u8, 1), result.code);

    // The artifact must not exist: strict aborts before anything is written.
    const io = testing.io;
    try testing.expectError(
        error.FileNotFound,
        std.Io.Dir.cwd().access(io, out_path, .{ .read = true }),
    );
}

test "cli build fails on a corpus that fails verification" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const corpus_dir = try writeCorpusFixture(tmp, true);
    defer testing.allocator.free(corpus_dir);
    // Drift the pinned file after the manifest was written.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "langref.html", .data = "tampered" });
    const out_path = try std.fs.path.join(testing.allocator, &.{ corpus_dir, "knowledge.zhg" });
    defer testing.allocator.free(out_path);

    const result = try runCli(&.{ "build", "--corpus", corpus_dir, "--out", out_path });
    defer freeRunResult(result);
    try testing.expectEqual(@as(u8, 1), result.code);
}

test "cli build without --out is a usage error" {
    const result = try runCli(&.{"build"});
    defer freeRunResult(result);
    try testing.expectEqual(@as(u8, 2), result.code);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "--out") != null);
}

test "cli inspect prints counts, diagnostics, and top modules" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const corpus_dir = try writeCorpusFixture(tmp, true);
    defer testing.allocator.free(corpus_dir);
    const out_path = try std.fs.path.join(testing.allocator, &.{ corpus_dir, "knowledge.zhg" });
    defer testing.allocator.free(out_path);

    const built = try runCli(&.{ "build", "--corpus", corpus_dir, "--out", out_path });
    defer freeRunResult(built);
    try testing.expectEqual(@as(u8, 0), built.code);

    const result = try runCli(&.{ "inspect", out_path });
    defer freeRunResult(result);
    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "nodes:") != null);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "edges:") != null);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "corpus 0.17.1") != null);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "dangling edges: 0") != null);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "std.foo") != null);
}

test "cli inspect rejects a file that is not an artifact" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const bad_path = try std.fs.path.join(testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "bad.zhg" });
    defer testing.allocator.free(bad_path);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "bad.zhg", .data = "not a zhg file" });

    const result = try runCli(&.{ "inspect", bad_path });
    defer freeRunResult(result);
    try testing.expectEqual(@as(u8, 1), result.code);
}

test "cli export writes JSONL to a file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const corpus_dir = try writeCorpusFixture(tmp, true);
    defer testing.allocator.free(corpus_dir);
    const out_path = try std.fs.path.join(testing.allocator, &.{ corpus_dir, "knowledge.zhg" });
    defer testing.allocator.free(out_path);
    const export_path = try std.fs.path.join(testing.allocator, &.{ corpus_dir, "export.jsonl" });
    defer testing.allocator.free(export_path);

    const built = try runCli(&.{ "build", "--corpus", corpus_dir, "--out", out_path });
    defer freeRunResult(built);
    try testing.expectEqual(@as(u8, 0), built.code);

    const result = try runCli(&.{ "export", out_path, "--out", export_path });
    defer freeRunResult(result);
    try testing.expectEqual(@as(u8, 0), result.code);

    const jsonl = try readFileOwned(export_path);
    defer testing.allocator.free(jsonl);
    try testing.expect(std.mem.indexOf(u8, jsonl, "\"type\":\"node\"") != null);
    try testing.expect(std.mem.indexOf(u8, jsonl, "\"type\":\"edge\"") != null);
}

test "cli export writes JSONL to stdout" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const corpus_dir = try writeCorpusFixture(tmp, true);
    defer testing.allocator.free(corpus_dir);
    const out_path = try std.fs.path.join(testing.allocator, &.{ corpus_dir, "knowledge.zhg" });
    defer testing.allocator.free(out_path);

    const built = try runCli(&.{ "build", "--corpus", corpus_dir, "--out", out_path });
    defer freeRunResult(built);
    try testing.expectEqual(@as(u8, 0), built.code);

    const result = try runCli(&.{ "export", out_path });
    defer freeRunResult(result);
    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "\"type\":\"node\"") != null);
}

test "cli end-to-end build from the pinned corpus" {
    // The one full-corpus CLI test: ~minutes, but the real command must work.
    const out_path = ".zig-cache/cli-e2e.zhg";
    const result = try runCli(&.{
        "build",
        "--corpus",
        "vendor/zig-0.17.1",
        "--out",
        out_path,
        "--json-report",
    });
    defer {
        freeRunResult(result);
        const io = testing.io;
        std.Io.Dir.cwd().deleteFile(io, out_path) catch {};
        const report_path = pipeline.companionPath(testing.allocator, out_path, ".json") catch null;
        if (report_path) |p| {
            std.Io.Dir.cwd().deleteFile(io, p) catch {};
            testing.allocator.free(p);
        }
    }
    try testing.expectEqual(@as(u8, 0), result.code);

    const bytes = try readFileOwned(out_path);
    defer testing.allocator.free(bytes);
    var decoded = try zhg.decode(testing.allocator, bytes);
    defer decoded.deinit();
    try testing.expectEqual(@as(usize, 0), decoded.graph.danglingEdgeCount());
    try testing.expect(decoded.stats.unresolved < decoded.stats.declarations);
}

test "cli build records assembly diagnostics in the JSON report" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // A langref without a grammar block produces a known assembly
    // diagnostic; the report must carry it, not just stdout.
    const corpus_dir = try writeCorpusFixture(tmp, false);
    defer testing.allocator.free(corpus_dir);
    const out_path = try std.fs.path.join(testing.allocator, &.{ corpus_dir, "knowledge.zhg" });
    defer testing.allocator.free(out_path);
    const report_path = try std.fs.path.join(testing.allocator, &.{ corpus_dir, "knowledge.json" });
    defer testing.allocator.free(report_path);

    const result = try runCli(&.{ "build", "--corpus", corpus_dir, "--out", out_path, "--json-report" });
    defer freeRunResult(result);
    try testing.expectEqual(@as(u8, 0), result.code);

    const Report = struct {
        counts: struct {
            diagnostics: u64,
            assembly_diagnostics: u64,
        },
        assembly_diagnostics: []struct {
            message: []const u8,
            path: ?[]const u8,
            line: ?u64,
        },
    };
    const report_bytes = try readFileOwned(report_path);
    defer testing.allocator.free(report_bytes);
    var parsed = try std.json.parseFromSlice(
        Report,
        testing.allocator,
        report_bytes,
        .{ .allocate = .alloc_always, .ignore_unknown_fields = true },
    );
    defer parsed.deinit();

    try testing.expect(parsed.value.counts.assembly_diagnostics > 0);
    try testing.expectEqual(parsed.value.counts.assembly_diagnostics, parsed.value.assembly_diagnostics.len);
    var found = false;
    for (parsed.value.assembly_diagnostics) |diag| {
        if (std.mem.indexOf(u8, diag.message, "no grammar block") != null) found = true;
    }
    try testing.expect(found);
}

test "cli build does not consume a flag as an option value" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const corpus_dir = try writeCorpusFixture(tmp, true);
    defer testing.allocator.free(corpus_dir);

    // `--out --strict` must be a usage error, not an artifact named
    // "--strict" (or a strict flag swallowed as the path).
    const result = try runCli(&.{ "build", "--corpus", corpus_dir, "--out", "--strict" });
    defer freeRunResult(result);
    try testing.expectEqual(@as(u8, 2), result.code);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "requires a value") != null);

    const corpus_result = try runCli(&.{ "build", "--corpus", "--json-report", "--out", "x.zhg" });
    defer freeRunResult(corpus_result);
    try testing.expectEqual(@as(u8, 2), corpus_result.code);
}

test "cli inspect labels graph issues separately from build diagnostics" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const corpus_dir = try writeCorpusFixture(tmp, false);
    defer testing.allocator.free(corpus_dir);
    const out_path = try std.fs.path.join(testing.allocator, &.{ corpus_dir, "knowledge.zhg" });
    defer testing.allocator.free(out_path);

    const built = try runCli(&.{ "build", "--corpus", corpus_dir, "--out", out_path, "--json-report" });
    defer freeRunResult(built);
    try testing.expectEqual(@as(u8, 0), built.code);

    const result = try runCli(&.{ "inspect", out_path });
    defer freeRunResult(result);
    try testing.expectEqual(@as(u8, 0), result.code);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "graph issues:") != null);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "build diagnostics:") != null);
    try testing.expect(std.mem.indexOf(u8, result.stdout, "no grammar block") != null);
}
