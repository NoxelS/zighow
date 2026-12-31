//! The offline build pipeline: corpus → assembly → index → validated ZHG1
//! artifact, with every output written atomically (temp file, then rename).
//!
//! Nothing here touches the network: the corpus is loaded from disk and
//! verified against its pinned manifest before a single node is minted.

const std = @import("std");
const corpus = @import("corpus");
const index_mod = @import("index.zig");
const report = @import("report.zig");
const stdlib = @import("stdlib.zig");
const zhg = @import("zhg.zig");

/// Failures this module raises on its own; every other error is propagated
/// from the loaders, extractor, serializer, or file system.
pub const Error = error{
    /// `--strict` was requested and the run produced at least one diagnostic
    /// (an assembly diagnostic or a graph issue); nothing was written.
    StrictDiagnostics,
};

/// Everything the `build` command can be told.
pub const BuildOptions = struct {
    /// Directory holding `manifest.json`, `langref.html`, and `sources.tar`.
    corpus_dir: []const u8 = "vendor/zig-0.17.1",
    /// Destination of the `.zhg` artifact (written atomically).
    out_path: []const u8,
    /// Also write the JSON companion report next to the artifact.
    json_report: bool = false,
    /// Also write a JSONL export next to the artifact.
    export_jsonl: bool = false,
    /// Abort with `error.StrictDiagnostics` before writing anything when the
    /// run reports any diagnostic.
    strict: bool = false,
};

/// What one successful `build` produced. Counts come straight from the
/// assembly stats and the graph; byte counts let the CLI report sizes
/// without re-stat'ing the files.
pub const BuildSummary = struct {
    artifact_bytes: usize,
    report_bytes: ?usize = null,
    jsonl_bytes: ?usize = null,
    nodes: usize,
    edges: usize,
    declarations: usize,
    examples: usize,
    exclusions: usize,
    unresolved: usize,
    /// Assembly diagnostics plus graph issues, before the strict gate.
    diagnostics: usize,
};

/// Runs the full offline build described by `opts` and returns the summary.
///
/// Order matters: the corpus is verified inside `stdlib.assemble` before any
/// node is minted, the graph is validated, and the strict gate runs before
/// the first byte is written, so a failed run never leaves a partial or
/// misleading artifact behind. Every file is written through `writeAtomic`.
pub fn build(allocator: std.mem.Allocator, opts: BuildOptions) !BuildSummary {
    var c = try corpus.load(opts.corpus_dir, allocator);
    defer c.deinit();

    var assembly = try stdlib.assemble(allocator, &c);
    defer assembly.deinit();
    try assembly.graph.validate();

    const diagnostics = assembly.diagnostics.len + assembly.graph.issues.items.len;
    if (opts.strict and diagnostics != 0) return error.StrictDiagnostics;

    var idx = try index_mod.build(allocator, &assembly.graph);
    defer idx.deinit(allocator);

    const artifact = zhg.Artifact{
        .graph = &assembly.graph,
        .index = &idx,
        .productions = assembly.productions,
        .stats = assembly.stats,
        .manifest = c.manifest,
    };
    const bytes = try zhg.encode(allocator, &artifact);
    defer allocator.free(bytes);

    var summary: BuildSummary = .{
        .artifact_bytes = bytes.len,
        .nodes = assembly.stats.nodes,
        .edges = assembly.stats.edges,
        .declarations = assembly.stats.declarations,
        .examples = assembly.stats.examples,
        .exclusions = assembly.stats.exclusions,
        .unresolved = assembly.stats.unresolved,
        .diagnostics = diagnostics,
    };

    try writeAtomic(opts.out_path, bytes);

    if (opts.json_report) {
        const path = try companionPath(allocator, opts.out_path, ".json");
        defer allocator.free(path);
        // The report shape is independent of `stdlib.Diagnostic` so
        // `report.zig` stays free of the extraction stack; the slices
        // borrow from the assembly and outlive the write.
        const diag_report = try allocator.alloc(report.AssemblyDiagnostic, assembly.diagnostics.len);
        defer allocator.free(diag_report);
        for (assembly.diagnostics, diag_report) |d, *row| {
            row.* = .{ .message = d.message, .path = d.path, .line = d.line };
        }
        var aw = std.Io.Writer.Allocating.init(allocator);
        defer aw.deinit();
        try report.writeJsonReport(&aw.writer, &artifact, diag_report);
        try writeAtomic(path, aw.written());
        summary.report_bytes = aw.written().len;
    }
    if (opts.export_jsonl) {
        const path = try companionPath(allocator, opts.out_path, ".jsonl");
        defer allocator.free(path);
        var aw = std.Io.Writer.Allocating.init(allocator);
        defer aw.deinit();
        try report.writeJsonl(&aw.writer, &assembly.graph);
        try writeAtomic(path, aw.written());
        summary.jsonl_bytes = aw.written().len;
    }

    return summary;
}

/// The companion path for `out_path` with `extension` in place of a `.zhg`
/// suffix (appended when the artifact name carries no such suffix). The
/// caller owns the returned slice.
pub fn companionPath(allocator: std.mem.Allocator, out_path: []const u8, extension: []const u8) ![]u8 {
    const dir = std.fs.path.dirname(out_path) orelse ".";
    const base = std.fs.path.basename(out_path);
    const stem = if (std.mem.endsWith(u8, base, ".zhg"))
        base[0 .. base.len - ".zhg".len]
    else
        base;
    const name = try std.fmt.allocPrint(allocator, "{s}{s}", .{ stem, extension });
    defer allocator.free(name);
    return std.fs.path.join(allocator, &.{ dir, name });
}

/// Writes `data` to `path` atomically: the payload lands in a temp file in
/// the destination directory (created if needed) and is renamed over the
/// target, so a reader never observes a half-written artifact and a failed
/// run leaves no partial file behind.
pub fn writeAtomic(path: []const u8, data: []const u8) !void {
    const io = std.Io.Threaded.global_single_threaded.io();
    var atomic = try std.Io.Dir.cwd().createFileAtomic(io, path, .{
        .replace = true,
        .make_path = true,
    });
    errdefer atomic.deinit(io);

    {
        var buffered: [64 * 1024]u8 = undefined;
        var writer = atomic.file.writer(io, &buffered);
        try writer.interface.writeAll(data);
        try writer.interface.flush();
    }
    try atomic.replace(io);
    atomic.deinit(io);
}
