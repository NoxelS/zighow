//! JSON report and JSONL export for the zighow knowledge graph.
//!
//! `writeJsonReport` writes one compact JSON object with the build counts,
//! assembly stats, the extractor's diagnostics, the non-fatal graph issues,
//! and the corpus manifest hashes — the companion of the `.zhg` artifact. `writeJsonl` writes one
//! JSON object per line for human inspection and downstream tooling: nodes
//! first in insertion order, then edges in the canonical
//! `(src, kind, dst, evidence)` order. Both write through a `std.Io.Writer`
//! and do no file I/O, so callers decide where the bytes go.

const std = @import("std");
const graph = @import("graph.zig");
const zhg = @import("zhg.zig");

/// One assembly diagnostic in report shape: the extractor's observation
/// plus its corpus location when it has one. Defined here, rather than
/// imported from `stdlib.zig`, so this module stays independent of the
/// extraction stack (`zhg.zig` reaches it).
pub const AssemblyDiagnostic = struct {
    message: []const u8,
    path: ?[]const u8 = null,
    line: ?usize = null,
};

/// Writes the JSON companion report for `artifact`. `assembly_diagnostics`
/// carries the extractor's non-fatal observations (excluded files and the
/// like); graph issues stay in their own `diagnostics` field, so the two
/// channels never merge.
pub fn writeJsonReport(
    writer: *std.Io.Writer,
    artifact: *const zhg.Artifact,
    assembly_diagnostics: []const AssemblyDiagnostic,
) !void {
    const manifest = artifact.manifest;
    const value = .{
        .format = "zighow-report",
        .report_version = 1,
        .corpus_version = manifest.version,
        .stats = .{
            .nodes = artifact.stats.nodes,
            .edges = artifact.stats.edges,
            .declarations = artifact.stats.declarations,
            .examples = artifact.stats.examples,
            .exclusions = artifact.stats.exclusions,
            .unresolved = artifact.stats.unresolved,
        },
        .counts = .{
            .nodes = artifact.graph.nodes.items.len,
            .edges = artifact.graph.edges.items.len,
            .terms = artifact.index.terms.len,
            .productions = artifact.productions.len,
            .diagnostics = artifact.graph.issues.items.len,
            .assembly_diagnostics = assembly_diagnostics.len,
        },
        .diagnostics = artifact.graph.issues.items,
        .assembly_diagnostics = assembly_diagnostics,
        .manifest = .{
            .version = manifest.version,
            .files = manifest.files,
            .counts = .{
                .headings = manifest.counts.headings,
                .pre_blocks = manifest.counts.pre_blocks,
                .grammar_rules = manifest.counts.grammar_rules,
                .std_files = manifest.counts.std_files,
                .std_bytes = manifest.counts.std_bytes,
                .ast_candidates = manifest.counts.ast_candidates,
                .ast_roots = manifest.counts.ast_roots,
                .ast_by_kind = manifest.counts.ast_by_kind,
            },
        },
    };
    try writer.print("{f}", .{std.json.fmt(value, .{})});
    try writer.writeAll("\n");
}

/// Writes one JSON object per line: every node in insertion order, then
/// every edge in the canonical `(src, kind, dst, evidence)` order. Edge
/// endpoints are node ids, so each line stands alone for inspection.
pub fn writeJsonl(writer: *std.Io.Writer, g: *const graph.Graph) !void {
    for (g.nodes.items) |node| {
        const value = .{
            .type = "node",
            .id = node.id,
            .kind = @tagName(node.kind),
            .title = node.title,
            .qualified_name = node.qualified_name,
            .summary = node.summary,
            .body = node.body,
            .signature_text = node.signature_text,
            .source_url = node.source_url,
            .source_path = node.source_path,
            .source_line = node.source_line,
            .aliases = node.aliases,
            .provenance = node.provenance,
        };
        try writer.print("{f}\n", .{std.json.fmt(value, .{})});
    }
    const sorted = try g.sortedEdges();
    defer g.allocator.free(sorted);
    for (sorted) |edge| {
        const value = .{
            .type = "edge",
            .src = g.nodes.items[edge.src].id,
            .dst = g.nodes.items[edge.dst].id,
            .kind = @tagName(edge.kind),
            .weight = edge.weight,
            .evidence = edge.evidence,
        };
        try writer.print("{f}\n", .{std.json.fmt(value, .{})});
    }
}
