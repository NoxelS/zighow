//! ZHG1 serializer, reader, and JSONL export for zighow.
//!
//! `encode` turns an [`Artifact`] into the checksummed `ZHG1` byte payload;
//! `decode` and `validate` read that payload back from a byte slice (never
//! from a file, so Phase 2 can embed the artifact in a generated module);
//! `report.zig` provides the companion JSON report and JSONL export.
//!
//! ## Wire format
//!
//! Little-endian fixed-width integers throughout. Every string is stored
//! once, length-prefixed, in the string table; all other sections reference
//! strings by 4-byte table index. `0xFFFF_FFFF` (`no_string`) marks an
//! absent optional field.
//!
//! ```text
//! header    "ZHG1" | format_version u16 | flags u32 | section_count u32 |
//!           corpus_version_len u16 | corpus_version bytes
//! directory section_count x { id u16 | offset u64 | size u64 }
//!           ids ascend from 1; offsets are absolute; sections follow the
//!           directory and never overlap
//! sections  strings, nodes, edges, adjacency, index, grammar, metadata
//!           (see the per-section layouts below)
//! footer    payload_len u64 | SHA-256 of all preceding bytes
//! ```
//!
//! Per-section layouts (counts are u32; all counts are bounds-checked
//! against the remaining section bytes before any allocation):
//!
//! - strings: count, then per string { len u32 | bytes }.
//! - nodes: count, then per node { id idx | kind u8 | title idx |
//!   qualified_name | summary | body | signature_text | source_url |
//!   source_path | source_line | provenance (each idx or `no_string`,
//!   except source_line, a u32 or `no_string`) | alias_count | alias idxs }.
//!   Node kinds and edge kinds are written with their `enum(u8)` tag; the
//!   reader rejects tags outside the declared vocabulary.
//! - edges: count, then per edge { src u32 | dst u32 | kind u8 |
//!   weight f32 | evidence idx }, sorted by `(src, kind, dst, evidence)`.
//! - adjacency: node_count u32, outgoing CSR { offsets (n+1) u32 |
//!   edge idxs }, incoming CSR { offsets (n+1) u32 | edge idxs }, both
//!   derived from the sorted edge order.
//! - index: doc_count u32 | avg_length f32 | doc_lengths (doc_count f32) |
//!   field_lengths (doc_count x 6 f32) | term_count u32 | per term
//!   { term idx | posting_count u32 | postings (node u32 | field_mask u8 |
//!   tf u32) }.
//! - grammar: count, then per production { name idx | text idx |
//!   ref_count u32 | ref idxs }.
//! - metadata: manifest { version idx | file_count u32 | per file
//!   { path idx | url idx | bytes u64 | sha256 idx } | counts { headings |
//!   pre_blocks | grammar_rules | std_files (u32) | std_bytes u64 |
//!   ast_candidates | ast_roots (u32) | by_kind_count u32 | per kind
//!   { kind idx | count u32 } } } | stats { nodes | edges | declarations |
//!   examples | exclusions | unresolved (u64) } | diagnostics { issue_count
//!   u32 | per issue { node_id idx | message idx } }.
//!
//! Writes are deterministic: the string table is built in traversal order
//! (nodes, edges, index, grammar, metadata), never from hash-map iteration,
//! and no timestamps or absolute paths enter the payload. The reader
//! validates magic, version, directory structure, the footer checksum,
//! every count against the remaining bytes, and every index/tag range
//! before exposing any data.

const std = @import("std");
const graph_mod = @import("graph.zig");
const index_mod = @import("index.zig");
const grammar_mod = @import("grammar.zig");
const corpus = @import("corpus");
const stats_mod = @import("stats.zig");
const report = @import("report.zig");

// ---------------------------------------------------------------------------
// Format constants.
// ---------------------------------------------------------------------------

/// Magic bytes at offset 0 of every `.zhg` payload.
pub const magic = "ZHG1";
/// The only format version this build reads and writes.
pub const format_version: u16 = 1;
/// Reserved header flags; nothing is set in Phase 1.
pub const flags: u32 = 0;

// Re-exports for modules rooted outside `src/` that cannot relative-import
// `index.zig`/`graph.zig` (e.g. `src/search/`, which is its own module root in
// the test build). They expose the same type identities the wire format uses.
pub const index = index_mod;
pub const graph = graph_mod;
/// SHA-256 digest length stored in the footer.
pub const sha256_len: usize = std.crypto.hash.sha2.Sha256.digest_length;
/// Footer size: the covered payload length (u64) followed by the digest.
pub const footer_len: usize = 8 + sha256_len;
/// Header bytes before the length-prefixed corpus version string.
pub const fixed_header_len: usize = 4 + 2 + 4 + 4;
/// One section-directory entry: id (u16), offset (u64), size (u64).
pub const dir_entry_len: usize = 2 + 8 + 8;
/// String-table index meaning "absent" for an optional node field.
pub const no_string: u32 = 0xFFFF_FFFF;

/// Section identifiers. The numeric values are part of the wire contract.
pub const SectionId = enum(u16) {
    strings = 1,
    nodes = 2,
    edges = 3,
    adjacency = 4,
    index = 5,
    grammar = 6,
    metadata = 7,
};

/// Every section, in directory order (ascending id). All are required.
pub const section_ids = [_]SectionId{ .strings, .nodes, .edges, .adjacency, .index, .grammar, .metadata };

pub const Error = error{
    /// The first four bytes are not `ZHG1`.
    BadMagic,
    /// The format version is not the one this build understands.
    UnsupportedVersion,
    /// The input ends before the data it describes: a short header, a
    /// section past the end, or a record count the remaining bytes cannot
    /// possibly carry.
    Truncated,
    /// The section directory is structurally invalid: ids out of order,
    /// overlapping sections, or a section placed before the directory.
    BadSection,
    /// The footer digest does not cover the payload unchanged.
    ChecksumMismatch,
    /// A well-formed section carries values the format cannot encode,
    /// such as an out-of-range string or node index or an unknown enum tag.
    InvalidData,
    /// A count does not fit the fixed-width field that carries it.
    Overflow,
};

// ---------------------------------------------------------------------------
// Public types.
// ---------------------------------------------------------------------------

/// One complete serialization payload: everything the artifact writer
/// persists. Task 10 maps an `Assembly`, an `Index`, and the corpus
/// `Manifest` into this shape; the serializer itself owns nothing and
/// borrows every input.
pub const Artifact = struct {
    graph: *const graph_mod.Graph,
    index: *const index_mod.Index,
    productions: []const grammar_mod.Production,
    stats: stats_mod.BuildStats,
    manifest: corpus.Manifest,
};

/// The parsed fixed header. `corpus_version` borrows from the input bytes
/// and stays valid as long as they do.
pub const Header = struct {
    format_version: u16,
    corpus_version: []const u8,
    flags: u32,
    section_count: u32,
};

/// A fully decoded artifact. Owns everything it exposes; free with
/// `deinit`. The graph is rebuilt through `Graph.addNode`/`addEdge`, so all
/// insertion-time invariants are re-enforced, and `validate` has been run
/// so `graph_mod.issues` reflects the decoded content.
pub const Decoded = struct {
    allocator: std.mem.Allocator,
    graph: graph_mod.Graph,
    index: index_mod.Index,
    productions: []grammar_mod.Production,
    stats: stats_mod.BuildStats,
    manifest: corpus.Manifest,

    pub fn deinit(self: *Decoded) void {
        self.graph.deinit();
        self.index.deinit(self.allocator);
        grammar_mod.free(self.allocator, self.productions);
        freeManifest(self.allocator, self.manifest);
        self.* = undefined;
    }
};

const SectionSpan = struct { offset: u64, size: u64 };

const Directory = struct {
    header: Header,
    sections: [section_ids.len]SectionSpan,
};

/// Minimum encoded record sizes, used to reject record counts that the
/// remaining bytes cannot possibly carry before any allocation happens.
const min_string_len: usize = 4;
const min_node_record_len: usize = 4 + 1 + 4 + 7 * 4 + 4 + 4;
const min_edge_record_len: usize = 4 + 4 + 1 + 4 + 4;
const min_posting_len: usize = 4 + 1 + 4;
const min_term_len: usize = 4 + 4;
const min_production_len: usize = 4 + 4 + 4;
const min_manifest_file_len: usize = 4 + 4 + 8 + 4;
const min_kind_count_len: usize = 4 + 4;
const min_issue_len: usize = 4 + 4;

// ---------------------------------------------------------------------------
// Encoding.
// ---------------------------------------------------------------------------

fn writeU16LE(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), value: u16) !void {
    var tmp: [2]u8 = undefined;
    std.mem.writeInt(u16, &tmp, value, .little);
    try buf.appendSlice(allocator, &tmp);
}

fn writeU32LE(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), value: u32) !void {
    var tmp: [4]u8 = undefined;
    std.mem.writeInt(u32, &tmp, value, .little);
    try buf.appendSlice(allocator, &tmp);
}

fn writeU64LE(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), value: u64) !void {
    var tmp: [8]u8 = undefined;
    std.mem.writeInt(u64, &tmp, value, .little);
    try buf.appendSlice(allocator, &tmp);
}

fn writeF32LE(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), value: f32) !void {
    var tmp: [4]u8 = undefined;
    std.mem.writeInt(u32, &tmp, @bitCast(value), .little);
    try buf.appendSlice(allocator, &tmp);
}

/// String interner. Lookup uses a hash map, but the encoded order is the
/// `list` append order — first use during a fixed traversal — so encoding
/// never depends on hash-map iteration.
const StringTable = struct {
    allocator: std.mem.Allocator,
    map: std.StringHashMap(u32),
    list: std.ArrayList([]const u8),

    fn init(allocator: std.mem.Allocator) StringTable {
        return .{
            .allocator = allocator,
            .map = std.StringHashMap(u32).init(allocator),
            .list = .empty,
        };
    }

    fn deinit(self: *StringTable) void {
        self.map.deinit();
        self.list.deinit(self.allocator);
    }

    fn intern(self: *StringTable, s: []const u8) !u32 {
        if (self.map.get(s)) |idx| return idx;
        const idx = std.math.cast(u32, self.list.items.len) orelse return error.Overflow;
        try self.list.append(self.allocator, s);
        try self.map.put(s, idx);
        return idx;
    }
};

fn writeOptionalString(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), table: *StringTable, value: ?[]const u8) !void {
    const s = value orelse {
        try writeU32LE(allocator, buf, no_string);
        return;
    };
    try writeU32LE(allocator, buf, try table.intern(s));
}

fn castU32(value: usize) !u32 {
    return std.math.cast(u32, value) orelse error.Overflow;
}

fn castU64(value: usize) !u64 {
    return std.math.cast(u64, value) orelse error.Overflow;
}

/// Encodes `artifact` into a freshly allocated `ZHG1` payload. No file I/O:
/// the caller decides where the bytes go.
pub fn encode(allocator: std.mem.Allocator, artifact: *const Artifact) ![]u8 {
    var table = StringTable.init(allocator);
    defer table.deinit();

    var strings_buf = std.ArrayList(u8).empty;
    var nodes_buf = std.ArrayList(u8).empty;
    var edges_buf = std.ArrayList(u8).empty;
    var adjacency_buf = std.ArrayList(u8).empty;
    var index_buf = std.ArrayList(u8).empty;
    var grammar_buf = std.ArrayList(u8).empty;
    var metadata_buf = std.ArrayList(u8).empty;

    // Section bodies are built in id order; interning happens while each
    // body is written, so the string table is complete before it is itself
    // serialized.
    try encodeNodes(allocator, &nodes_buf, &table, artifact.graph);
    try encodeEdges(allocator, &edges_buf, &adjacency_buf, &table, artifact.graph);
    try encodeIndex(allocator, &index_buf, &table, artifact.index);
    try encodeGrammar(allocator, &grammar_buf, &table, artifact.productions);
    try encodeMetadata(allocator, &metadata_buf, &table, artifact);

    try writeU32LE(allocator, &strings_buf, try castU32(table.list.items.len));
    for (table.list.items) |s| {
        try writeU32LE(allocator, &strings_buf, try castU32(s.len));
        try strings_buf.appendSlice(allocator, s);
    }

    const bodies = [_]*std.ArrayList(u8){
        &strings_buf, &nodes_buf, &edges_buf, &adjacency_buf, &index_buf, &grammar_buf, &metadata_buf,
    };

    const cv_len = try castU32(artifact.manifest.version.len);
    if (cv_len > std.math.maxInt(u16)) return error.Overflow;
    const header_size = fixed_header_len + 2 + artifact.manifest.version.len;
    const dir_len = section_ids.len * dir_entry_len;

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    var buffers_freed = false;
    errdefer {
        if (!buffers_freed) {
            strings_buf.deinit(allocator);
            nodes_buf.deinit(allocator);
            edges_buf.deinit(allocator);
            adjacency_buf.deinit(allocator);
            index_buf.deinit(allocator);
            grammar_buf.deinit(allocator);
            metadata_buf.deinit(allocator);
        }
    }
    var total: usize = header_size + dir_len + footer_len;
    for (bodies) |b| total += b.items.len;
    try out.ensureTotalCapacity(allocator, total);

    try out.appendSlice(allocator, magic);
    try writeU16LE(allocator, &out, format_version);
    try writeU32LE(allocator, &out, flags);
    try writeU32LE(allocator, &out, @intCast(section_ids.len));
    try writeU16LE(allocator, &out, @intCast(cv_len));
    try out.appendSlice(allocator, artifact.manifest.version);

    // Directory: offsets depend only on the fixed sizes plus section sizes.
    var offsets: [section_ids.len]u64 = undefined;
    var cursor: u64 = header_size + dir_len;
    for (bodies, 0..) |b, i| {
        offsets[i] = cursor;
        cursor += b.items.len;
    }
    for (section_ids, bodies, offsets) |id, b, offset| {
        try writeU16LE(allocator, &out, @backingInt(id));
        try writeU64LE(allocator, &out, offset);
        try writeU64LE(allocator, &out, b.items.len);
    }

    for (bodies) |b| try out.appendSlice(allocator, b.items);
    buffers_freed = true;
    for (bodies) |b| b.deinit(allocator);

    try writeU64LE(allocator, &out, out.items.len);
    var digest: [sha256_len]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(out.items, &digest, .{});
    try out.appendSlice(allocator, &digest);
    return out.toOwnedSlice(allocator);
}

fn encodeNodes(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), table: *StringTable, g: *const graph_mod.Graph) !void {
    try writeU32LE(allocator, buf, try castU32(g.nodes.items.len));
    for (g.nodes.items) |node| {
        try writeU32LE(allocator, buf, try table.intern(node.id));
        try buf.append(allocator, @backingInt(node.kind));
        try writeU32LE(allocator, buf, try table.intern(node.title));
        try writeOptionalString(allocator, buf, table, node.qualified_name);
        try writeOptionalString(allocator, buf, table, node.summary);
        try writeOptionalString(allocator, buf, table, node.body);
        try writeOptionalString(allocator, buf, table, node.signature_text);
        try writeOptionalString(allocator, buf, table, node.source_url);
        try writeOptionalString(allocator, buf, table, node.source_path);
        if (node.source_line) |line| {
            try writeU32LE(allocator, buf, line);
        } else {
            try writeU32LE(allocator, buf, no_string);
        }
        try writeOptionalString(allocator, buf, table, node.provenance);
        try writeU32LE(allocator, buf, try castU32(node.aliases.len));
        for (node.aliases) |alias| try writeU32LE(allocator, buf, try table.intern(alias));
    }
}

fn encodeEdges(
    allocator: std.mem.Allocator,
    edges_buf: *std.ArrayList(u8),
    adjacency_buf: *std.ArrayList(u8),
    table: *StringTable,
    g: *const graph_mod.Graph,
) !void {
    const sorted = try g.sortedEdges();
    defer allocator.free(sorted);

    try writeU32LE(allocator, edges_buf, try castU32(sorted.len));
    for (sorted) |edge| {
        try writeU32LE(allocator, edges_buf, edge.src);
        try writeU32LE(allocator, edges_buf, edge.dst);
        try edges_buf.append(allocator, @backingInt(edge.kind));
        try writeF32LE(allocator, edges_buf, edge.weight);
        try writeU32LE(allocator, edges_buf, try table.intern(edge.evidence));
    }

    // Adjacency CSR, derived from the same sorted order: outgoing lists
    // follow `(src, kind, dst, evidence)` order per node, incoming lists
    // follow the same global order restricted to the target node.
    const node_count = try castU32(g.nodes.items.len);

    var out_offsets = try allocator.alloc(u32, node_count + 1);
    defer allocator.free(out_offsets);
    var in_offsets = try allocator.alloc(u32, node_count + 1);
    defer allocator.free(in_offsets);
    @memset(out_offsets, 0);
    @memset(in_offsets, 0);
    for (sorted) |edge| {
        out_offsets[edge.src + 1] += 1;
        in_offsets[edge.dst + 1] += 1;
    }
    for (1..node_count + 1) |i| {
        out_offsets[i] += out_offsets[i - 1];
        in_offsets[i] += in_offsets[i - 1];
    }

    var out_cursor = try allocator.alloc(u32, node_count);
    defer allocator.free(out_cursor);
    var in_cursor = try allocator.alloc(u32, node_count);
    defer allocator.free(in_cursor);
    @memcpy(out_cursor, out_offsets[0..node_count]);
    @memcpy(in_cursor, in_offsets[0..node_count]);
    var out_list = try allocator.alloc(u32, sorted.len);
    defer allocator.free(out_list);
    var in_list = try allocator.alloc(u32, sorted.len);
    defer allocator.free(in_list);
    for (sorted, 0..) |edge, i| {
        out_list[out_cursor[edge.src]] = @intCast(i);
        out_cursor[edge.src] += 1;
        in_list[in_cursor[edge.dst]] = @intCast(i);
        in_cursor[edge.dst] += 1;
    }

    try writeU32LE(allocator, adjacency_buf, node_count);
    for (out_offsets) |v| try writeU32LE(allocator, adjacency_buf, v);
    for (out_list) |v| try writeU32LE(allocator, adjacency_buf, v);
    for (in_offsets) |v| try writeU32LE(allocator, adjacency_buf, v);
    for (in_list) |v| try writeU32LE(allocator, adjacency_buf, v);
}

fn encodeIndex(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), table: *StringTable, idx: *const index_mod.Index) !void {
    try writeU32LE(allocator, buf, idx.doc_count);
    try writeF32LE(allocator, buf, idx.avg_length);
    for (idx.doc_lengths) |v| try writeF32LE(allocator, buf, v);
    for (idx.field_lengths) |lengths| {
        for (lengths) |v| try writeF32LE(allocator, buf, v);
    }
    try writeU32LE(allocator, buf, try castU32(idx.terms.len));
    for (idx.terms) |tp| {
        try writeU32LE(allocator, buf, try table.intern(tp.term));
        try writeU32LE(allocator, buf, try castU32(tp.postings.len));
        for (tp.postings) |p| {
            try writeU32LE(allocator, buf, p.node);
            try buf.append(allocator, p.field_mask);
            try writeU32LE(allocator, buf, p.tf);
        }
    }
}

fn encodeGrammar(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), table: *StringTable, productions: []const grammar_mod.Production) !void {
    try writeU32LE(allocator, buf, try castU32(productions.len));
    for (productions) |p| {
        try writeU32LE(allocator, buf, try table.intern(p.name));
        try writeU32LE(allocator, buf, try table.intern(p.text));
        try writeU32LE(allocator, buf, try castU32(p.refs.len));
        for (p.refs) |r| try writeU32LE(allocator, buf, try table.intern(r));
    }
}

fn encodeMetadata(allocator: std.mem.Allocator, buf: *std.ArrayList(u8), table: *StringTable, artifact: *const Artifact) !void {
    const manifest = artifact.manifest;
    try writeU32LE(allocator, buf, try table.intern(manifest.version));
    try writeU32LE(allocator, buf, try castU32(manifest.files.len));
    for (manifest.files) |file| {
        try writeU32LE(allocator, buf, try table.intern(file.path));
        try writeU32LE(allocator, buf, try table.intern(file.url));
        try writeU64LE(allocator, buf, file.bytes);
        try writeU32LE(allocator, buf, try table.intern(file.sha256));
    }
    const counts = manifest.counts;
    try writeU32LE(allocator, buf, counts.headings);
    try writeU32LE(allocator, buf, counts.pre_blocks);
    try writeU32LE(allocator, buf, counts.grammar_rules);
    try writeU32LE(allocator, buf, counts.std_files);
    try writeU64LE(allocator, buf, counts.std_bytes);
    try writeU32LE(allocator, buf, counts.ast_candidates);
    try writeU32LE(allocator, buf, counts.ast_roots);
    try writeU32LE(allocator, buf, try castU32(counts.ast_by_kind.len));
    for (counts.ast_by_kind) |entry| {
        try writeU32LE(allocator, buf, try table.intern(entry.kind));
        try writeU32LE(allocator, buf, entry.count);
    }
    const stats = artifact.stats;
    try writeU64LE(allocator, buf, try castU64(stats.nodes));
    try writeU64LE(allocator, buf, try castU64(stats.edges));
    try writeU64LE(allocator, buf, try castU64(stats.declarations));
    try writeU64LE(allocator, buf, try castU64(stats.examples));
    try writeU64LE(allocator, buf, try castU64(stats.exclusions));
    try writeU64LE(allocator, buf, try castU64(stats.unresolved));
    try writeU32LE(allocator, buf, try castU32(artifact.graph.issues.items.len));
    for (artifact.graph.issues.items) |issue| {
        try writeU32LE(allocator, buf, try table.intern(issue.node_id));
        try writeU32LE(allocator, buf, try table.intern(issue.message));
    }
}

// ---------------------------------------------------------------------------
// Validation and decoding.
// ---------------------------------------------------------------------------

/// Offset at which the section directory begins. The caller must have
/// verified that `bytes` holds at least the 16-byte fixed header prefix.
fn header_len(bytes: []const u8) usize {
    const cv_len = std.mem.readInt(u16, bytes[14..16], .little);
    return fixed_header_len + 2 + cv_len;
}

/// Parses and validates the fixed header and section directory, and
/// verifies the footer checksum. Structure is validated before any
/// section content is interpreted, so a caller never sees data from a
/// malformed directory or an unchecksummed payload.
fn parseDirectory(bytes: []const u8) !Directory {
    if (bytes.len < fixed_header_len + 2) return error.Truncated;
    if (!std.mem.eql(u8, bytes[0..4], magic)) return error.BadMagic;
    const version = std.mem.readInt(u16, bytes[4..6], .little);
    if (version != format_version) return error.UnsupportedVersion;
    const header_flags = std.mem.readInt(u32, bytes[6..10], .little);
    const section_count = std.mem.readInt(u32, bytes[10..14], .little);
    if (section_count != section_ids.len) return error.BadSection;

    const dir_start = header_len(bytes);
    const dir_end = dir_start + section_ids.len * dir_entry_len;
    if (bytes.len < dir_end + footer_len) return error.Truncated;

    var sections: [section_ids.len]SectionSpan = undefined;
    const payload_limit: u64 = @intCast(bytes.len - footer_len);
    for (section_ids, 0..) |id, i| {
        const entry = bytes[dir_start + i * dir_entry_len ..][0..dir_entry_len];
        if (std.mem.readInt(u16, entry[0..2], .little) != @backingInt(id)) return error.BadSection;
        const offset = std.mem.readInt(u64, entry[2..10], .little);
        const size = std.mem.readInt(u64, entry[10..18], .little);
        if (offset < dir_end) return error.BadSection;
        if (offset > payload_limit or size > payload_limit - offset) return error.Truncated;
        if (i != 0) {
            const prev = sections[i - 1];
            if (offset < prev.offset + prev.size) return error.BadSection;
        }
        sections[i] = .{ .offset = offset, .size = size };
    }

    // Footer: anchored to the end of the file. The stored payload length
    // must match the file exactly, and the digest must cover every byte
    // before itself — header, directory, sections, and the payload length
    // field — unchanged.
    const footer_start = bytes.len - footer_len;
    const file_payload_len: u64 = @intCast(footer_start);
    const stored_payload_len = std.mem.readInt(u64, bytes[footer_start..][0..8], .little);
    if (stored_payload_len > file_payload_len) return error.Truncated;
    if (stored_payload_len < file_payload_len) return error.BadSection;
    const digest_start = bytes.len - sha256_len;
    var digest: [sha256_len]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes[0..digest_start], &digest, .{});
    if (!std.mem.eql(u8, bytes[digest_start..], &digest)) return error.ChecksumMismatch;

    return .{
        .header = .{
            .format_version = version,
            .corpus_version = bytes[16 .. 16 + std.mem.readInt(u16, bytes[14..16], .little)],
            .flags = header_flags,
            .section_count = section_count,
        },
        .sections = sections,
    };
}

/// Validates magic, version, section directory structure, and the footer
/// checksum of an encoded payload, and returns the parsed header. No
/// section content is interpreted; `decode` performs the full checks.
pub fn validate(bytes: []const u8) !Header {
    const dir = try parseDirectory(bytes);
    return dir.header;
}

/// Byte range of one encoded section, located through the directory.
fn sectionBytes(bytes: []const u8, dir: Directory, id: SectionId) []const u8 {
    for (section_ids, dir.sections) |candidate, span| {
        if (candidate == id) return bytes[span.offset..][0..span.size];
    }
    unreachable;
}

/// A cursor over one section's bytes. Every read is bounds-checked;
/// `requireEnd` rejects trailing bytes so no section can smuggle content.
const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    fn remaining(self: *Reader) usize {
        return self.bytes.len - self.pos;
    }

    fn take(self: *Reader, n: usize) ![]const u8 {
        if (n > self.remaining()) return error.Truncated;
        defer self.pos += n;
        return self.bytes[self.pos..][0..n];
    }

    fn readU8(self: *Reader) !u8 {
        return (try self.take(1))[0];
    }

    fn readU16(self: *Reader) !u16 {
        return std.mem.readInt(u16, (try self.take(2))[0..2], .little);
    }

    fn readU32(self: *Reader) !u32 {
        return std.mem.readInt(u32, (try self.take(4))[0..4], .little);
    }

    fn readU64(self: *Reader) !u64 {
        return std.mem.readInt(u64, (try self.take(8))[0..8], .little);
    }

    fn readF32(self: *Reader) !f32 {
        return @bitCast(try self.readU32());
    }

    /// Reads a record count, refusing any count that the remaining bytes
    /// could not carry at `min_record_len` bytes each. This is the
    /// bounds-before-allocation gate every sized array passes through.
    fn readCount(self: *Reader, min_record_len: usize) !u32 {
        const count = try self.readU32();
        if (@as(usize, count) > self.remaining() / min_record_len) return error.Truncated;
        return count;
    }

    /// Reads an enum tag, rejecting values outside the declared
    /// vocabulary.
    fn readTag(self: *Reader, tag_count: usize) !u8 {
        const tag = try self.readU8();
        if (tag >= tag_count) return error.InvalidData;
        return tag;
    }

    fn readString(self: *Reader, strings: []const []const u8) ![]const u8 {
        const idx = try self.readU32();
        if (idx >= strings.len) return error.InvalidData;
        return strings[idx];
    }

    fn readOptionalString(self: *Reader, strings: []const []const u8) !?[]const u8 {
        const idx = try self.readU32();
        if (idx == no_string) return null;
        if (idx >= strings.len) return error.InvalidData;
        return strings[idx];
    }

    fn requireEnd(self: *Reader) !void {
        if (self.pos != self.bytes.len) return error.InvalidData;
    }
};

/// Decodes an encoded payload. Every count is bounds-checked against the
/// remaining section bytes before allocation, every index and enum tag is
/// range-checked, and the graph is rebuilt through the public `Graph` API
/// so insertion-time invariants are re-enforced. The decoded artifact owns
/// all of its memory and can outlive the input bytes.
pub fn decode(allocator: std.mem.Allocator, bytes: []const u8) !Decoded {
    const dir = try parseDirectory(bytes);

    var g = graph_mod.Graph.init(allocator);
    errdefer g.deinit();

    const strings = try decodeStrings(allocator, sectionBytes(bytes, dir, .strings));
    var strings_freed = false;
    errdefer if (!strings_freed) allocator.free(strings);

    try decodeNodes(allocator, sectionBytes(bytes, dir, .nodes), strings, &g);
    try decodeEdges(sectionBytes(bytes, dir, .edges), strings, &g);
    try decodeAdjacency(sectionBytes(bytes, dir, .adjacency), &g);

    var decoded_index = try decodeIndex(allocator, sectionBytes(bytes, dir, .index), strings, g.nodes.items.len);
    errdefer decoded_index.deinit(allocator);

    const productions = try decodeGrammar(allocator, sectionBytes(bytes, dir, .grammar), strings);
    errdefer grammar_mod.free(allocator, productions);

    const meta = try decodeMetadata(allocator, sectionBytes(bytes, dir, .metadata), strings);
    errdefer freeManifest(allocator, meta.manifest);

    // The last consumer of the string table is the metadata section; from
    // here on nothing borrows the slices, so the table can be released.
    strings_freed = true;
    allocator.free(strings);

    try g.validate();

    return .{
        .allocator = allocator,
        .graph = g,
        .index = decoded_index,
        .productions = productions,
        .stats = meta.stats,
        .manifest = meta.manifest,
    };
}

fn decodeStrings(allocator: std.mem.Allocator, section: []const u8) ![][]const u8 {
    var r = Reader{ .bytes = section };
    const count = try r.readCount(min_string_len);
    const strings = try allocator.alloc([]const u8, count);
    errdefer allocator.free(strings);
    for (strings) |*slot| {
        const len = try r.readU32();
        slot.* = try r.take(len);
    }
    try r.requireEnd();
    return strings;
}

fn decodeNodes(allocator: std.mem.Allocator, section: []const u8, strings: [][]const u8, g: *graph_mod.Graph) !void {
    var r = Reader{ .bytes = section };
    const count = try r.readCount(min_node_record_len);
    for (0..count) |_| {
        const id = try r.readString(strings);
        const kind = try r.readTag(@typeInfo(graph_mod.NodeKind).@"enum".field_names.len);
        const title = try r.readString(strings);
        const qualified_name = try r.readOptionalString(strings);
        const summary = try r.readOptionalString(strings);
        const body = try r.readOptionalString(strings);
        const signature_text = try r.readOptionalString(strings);
        const source_url = try r.readOptionalString(strings);
        const source_path = try r.readOptionalString(strings);
        const line = try r.readU32();
        const provenance = try r.readOptionalString(strings);
        const alias_count = try r.readCount(min_string_len);
        const aliases = try allocator.alloc([]const u8, alias_count);
        for (aliases) |*slot| {
            slot.* = r.readString(strings) catch |err| {
                allocator.free(aliases);
                return err;
            };
        }
        // `addNode` deep-copies everything it stores, so the borrowed
        // string slices and the alias slice can be released right away.
        _ = g.addNode(.{
            .id = id,
            .kind = @fromBackingInt(@intCast(kind)),
            .title = title,
            .qualified_name = qualified_name,
            .summary = summary,
            .body = body,
            .signature_text = signature_text,
            .source_url = source_url,
            .source_path = source_path,
            .source_line = if (line == no_string) null else line,
            .aliases = aliases,
            .provenance = provenance,
        }) catch |err| {
            allocator.free(aliases);
            return err;
        };
        allocator.free(aliases);
    }
    try r.requireEnd();
}

fn decodeEdges(section: []const u8, strings: [][]const u8, g: *graph_mod.Graph) !void {
    var r = Reader{ .bytes = section };
    const node_count = g.nodes.items.len;
    const count = try r.readCount(min_edge_record_len);
    for (0..count) |_| {
        const src = try r.readU32();
        const dst = try r.readU32();
        if (src >= node_count or dst >= node_count) return error.InvalidData;
        const kind = try r.readTag(@typeInfo(graph_mod.EdgeKind).@"enum".field_names.len);
        const weight = try r.readF32();
        const evidence = try r.readString(strings);
        try g.addEdge(src, dst, @fromBackingInt(@intCast(kind)), weight, evidence);
    }
    try r.requireEnd();
}

fn decodeAdjacency(section: []const u8, g: *const graph_mod.Graph) !void {
    const allocator = g.allocator;
    const node_count = std.math.cast(u32, g.nodes.items.len) orelse return error.Overflow;
    const edge_count = std.math.cast(u32, g.edges.items.len) orelse return error.Overflow;

    var r = Reader{ .bytes = section };
    const declared = try r.readU32();
    if (declared != node_count) return error.InvalidData;

    // Outgoing CSR: offsets must start at zero, ascend, and end at the
    // edge count; every listed edge must actually originate from the node.
    var out_offsets = try allocator.alloc(u32, node_count + 1);
    defer allocator.free(out_offsets);
    var i: u32 = 0;
    var previous: u32 = 0;
    while (i <= node_count) : (i += 1) {
        const value = try r.readU32();
        if (i == 0) {
            if (value != 0) return error.InvalidData;
        } else if (value < previous) return error.InvalidData;
        out_offsets[i] = value;
        previous = value;
    }
    if (out_offsets[node_count] != edge_count) return error.InvalidData;
    for (out_offsets[0..node_count], 0..) |start, node| {
        for (start..out_offsets[node + 1]) |_| {
            const edge_idx = try r.readU32();
            if (edge_idx >= edge_count) return error.InvalidData;
            if (g.edges.items[edge_idx].src != node) return error.InvalidData;
        }
    }

    // Incoming CSR: same shape, but listed edges must target the node.
    var in_offsets = try allocator.alloc(u32, node_count + 1);
    defer allocator.free(in_offsets);
    i = 0;
    previous = 0;
    while (i <= node_count) : (i += 1) {
        const value = try r.readU32();
        if (i == 0) {
            if (value != 0) return error.InvalidData;
        } else if (value < previous) return error.InvalidData;
        in_offsets[i] = value;
        previous = value;
    }
    if (in_offsets[node_count] != edge_count) return error.InvalidData;
    for (in_offsets[0..node_count], 0..) |start, node| {
        for (start..in_offsets[node + 1]) |_| {
            const edge_idx = try r.readU32();
            if (edge_idx >= edge_count) return error.InvalidData;
            if (g.edges.items[edge_idx].dst != node) return error.InvalidData;
        }
    }
    try r.requireEnd();
}

fn decodeIndex(allocator: std.mem.Allocator, section: []const u8, strings: [][]const u8, node_count: usize) !index_mod.Index {
    var r = Reader{ .bytes = section };
    const doc_count = try r.readU32();
    if (@as(usize, doc_count) != node_count) return error.InvalidData;
    const avg_length = try r.readF32();

    const doc_lengths = try allocator.alloc(f32, doc_count);
    errdefer allocator.free(doc_lengths);
    for (doc_lengths) |*v| v.* = try r.readF32();

    const field_lengths = try allocator.alloc(index_mod.FieldLengths, doc_count);
    errdefer allocator.free(field_lengths);
    for (field_lengths) |*lengths| {
        for (lengths) |*v| v.* = try r.readF32();
    }

    const term_count = try r.readCount(min_term_len);
    const terms = try allocator.alloc(index_mod.TermPostings, term_count);
    var terms_done: usize = 0;
    errdefer {
        for (terms[0..terms_done]) |tp| {
            allocator.free(tp.term);
            allocator.free(tp.postings);
        }
        allocator.free(terms);
    }
    for (terms) |*slot| {
        const term_text = try r.readString(strings);
        const posting_count = try r.readCount(min_posting_len);
        const term = try allocator.dupe(u8, term_text);
        const postings = try allocator.alloc(index_mod.Posting, posting_count);
        var complete = false;
        defer if (!complete) {
            allocator.free(postings);
            allocator.free(term);
        };
        for (postings) |*p| {
            const node = try r.readU32();
            if (@as(usize, node) >= node_count) return error.InvalidData;
            const mask = try r.readU8();
            // A mask carries exactly one field bit (see index.zig).
            if (mask == 0 or (mask & (mask - 1)) != 0 or mask > 32) return error.InvalidData;
            p.* = .{ .node = node, .field_mask = mask, .tf = try r.readU32() };
        }
        slot.* = .{ .term = term, .postings = postings };
        terms_done += 1;
        complete = true;
    }
    try r.requireEnd();
    return .{
        .terms = terms,
        .doc_lengths = doc_lengths,
        .field_lengths = field_lengths,
        .doc_count = doc_count,
        .avg_length = avg_length,
    };
}

fn decodeGrammar(allocator: std.mem.Allocator, section: []const u8, strings: [][]const u8) ![]grammar_mod.Production {
    var r = Reader{ .bytes = section };
    const count = try r.readCount(min_production_len);
    const productions = try allocator.alloc(grammar_mod.Production, count);
    var done: usize = 0;
    errdefer {
        for (productions[0..done]) |p| freeProduction(allocator, p);
        allocator.free(productions);
    }
    for (productions) |*slot| {
        const name_text = try r.readString(strings);
        const text_text = try r.readString(strings);
        const ref_count = try r.readCount(min_string_len);
        const name = try allocator.dupe(u8, name_text);
        const text = allocator.dupe(u8, text_text) catch |err| {
            allocator.free(name);
            return err;
        };
        const refs = allocator.alloc([]const u8, ref_count) catch |err| {
            allocator.free(name);
            allocator.free(text);
            return err;
        };
        var refs_done: usize = 0;
        var complete = false;
        defer if (!complete) {
            for (refs[0..refs_done]) |ref| allocator.free(ref);
            allocator.free(refs);
            allocator.free(text);
            allocator.free(name);
        };
        for (refs) |*ref| {
            ref.* = try allocator.dupe(u8, try r.readString(strings));
            refs_done += 1;
        }
        slot.* = .{ .name = name, .text = text, .refs = refs };
        done += 1;
        complete = true;
    }
    try r.requireEnd();
    return productions;
}

fn freeProduction(allocator: std.mem.Allocator, p: grammar_mod.Production) void {
    allocator.free(p.name);
    allocator.free(p.text);
    for (p.refs) |ref| allocator.free(ref);
    allocator.free(p.refs);
}

const DecodedMetadata = struct {
    stats: stats_mod.BuildStats,
    manifest: corpus.Manifest,
};

fn decodeMetadata(allocator: std.mem.Allocator, section: []const u8, strings: [][]const u8) !DecodedMetadata {
    var r = Reader{ .bytes = section };

    const version = try allocator.dupe(u8, try r.readString(strings));
    errdefer allocator.free(version);

    const file_count = try r.readCount(min_manifest_file_len);
    const files = try allocator.alloc(corpus.File, file_count);
    var files_done: usize = 0;
    errdefer {
        for (files[0..files_done]) |file| {
            allocator.free(file.path);
            allocator.free(file.url);
            allocator.free(file.sha256);
        }
        allocator.free(files);
    }
    for (files) |*slot| {
        const path_text = try r.readString(strings);
        const url_text = try r.readString(strings);
        const bytes = try r.readU64();
        const sha_text = try r.readString(strings);
        const path = try allocator.dupe(u8, path_text);
        const url = allocator.dupe(u8, url_text) catch |err| {
            allocator.free(path);
            return err;
        };
        const sha = allocator.dupe(u8, sha_text) catch |err| {
            allocator.free(path);
            allocator.free(url);
            return err;
        };
        slot.* = .{ .path = path, .url = url, .bytes = bytes, .sha256 = sha };
        files_done += 1;
    }

    const headings = try r.readU32();
    const pre_blocks = try r.readU32();
    const grammar_rules = try r.readU32();
    const std_files = try r.readU32();
    const std_bytes = try r.readU64();
    const ast_candidates = try r.readU32();
    const ast_roots = try r.readU32();

    const kind_count = try r.readCount(min_kind_count_len);
    const kinds = try allocator.alloc(corpus.KindCount, kind_count);
    var kinds_done: usize = 0;
    errdefer {
        for (kinds[0..kinds_done]) |entry| allocator.free(entry.kind);
        allocator.free(kinds);
    }
    for (kinds) |*slot| {
        const kind_text = try r.readString(strings);
        const count = try r.readU32();
        const kind = try allocator.dupe(u8, kind_text);
        slot.* = .{ .kind = kind, .count = count };
        kinds_done += 1;
    }

    const stats = stats_mod.BuildStats{
        .nodes = try castUsize(try r.readU64()),
        .edges = try castUsize(try r.readU64()),
        .declarations = try castUsize(try r.readU64()),
        .examples = try castUsize(try r.readU64()),
        .exclusions = try castUsize(try r.readU64()),
        .unresolved = try castUsize(try r.readU64()),
    };

    // The diagnostics summary is parsed for structure and then discarded:
    // the decoded graph rebuilds its own issues through `validate`.
    const issue_count = try r.readCount(min_issue_len);
    for (0..issue_count) |_| {
        _ = try r.readString(strings);
        _ = try r.readString(strings);
    }
    try r.requireEnd();

    return .{
        .stats = stats,
        .manifest = .{
            .version = version,
            .files = files,
            .counts = .{
                .headings = headings,
                .pre_blocks = pre_blocks,
                .grammar_rules = grammar_rules,
                .std_files = std_files,
                .std_bytes = std_bytes,
                .ast_candidates = ast_candidates,
                .ast_roots = ast_roots,
                .ast_by_kind = kinds,
            },
        },
    };
}

fn castUsize(value: u64) !usize {
    return std.math.cast(usize, value) orelse error.Overflow;
}

fn freeManifest(allocator: std.mem.Allocator, manifest: corpus.Manifest) void {
    allocator.free(manifest.version);
    for (manifest.files) |file| {
        allocator.free(file.path);
        allocator.free(file.url);
        allocator.free(file.sha256);
    }
    allocator.free(manifest.files);
    for (manifest.counts.ast_by_kind) |entry| allocator.free(entry.kind);
    allocator.free(manifest.counts.ast_by_kind);
}

// ---------------------------------------------------------------------------
// Test fixtures. The fixture graph/index are hand-built, never the pinned
// corpus assembly, so these tests stay fast and hermetic.
// ---------------------------------------------------------------------------

const testing = std.testing;

const Fixture = struct {
    allocator: std.mem.Allocator,
    graph: graph_mod.Graph,
    index: index_mod.Index,
    index_built: bool = false,
    productions: []grammar_mod.Production = &.{},
    productions_built: bool = false,
    stats: stats_mod.BuildStats = .{
        .nodes = 0,
        .edges = 0,
        .declarations = 0,
        .examples = 0,
        .exclusions = 0,
        .unresolved = 0,
    },
    manifest: corpus.Manifest = .{ .version = "", .files = &.{}, .counts = .{
        .headings = 0,
        .pre_blocks = 0,
        .grammar_rules = 0,
        .std_files = 0,
        .std_bytes = 0,
        .ast_candidates = 0,
        .ast_roots = 0,
        .ast_by_kind = &.{},
    } },
    manifest_built: bool = false,

    fn init(allocator: std.mem.Allocator) !Fixture {
        var self = Fixture{
            .allocator = allocator,
            .graph = graph_mod.Graph.init(allocator),
            .index = .{ .terms = &.{}, .doc_lengths = &.{}, .field_lengths = &.{}, .doc_count = 0, .avg_length = 0.0 },
        };
        errdefer self.deinit();

        // The section carries quotes and a newline in its summary so JSONL
        // escaping gets exercised by the export tests.
        const section = try self.graph.addNode(.{
            .id = "lang:Expression",
            .kind = .section,
            .title = "Expression",
            .qualified_name = "lang:Expression",
            .summary = "He said \"hi\"\nsecond line",
            .body = "An expression combines terms.",
            .source_url = "https://ziglang.org/documentation/0.17.1/#Expression",
            .source_path = "langref.html",
            .source_line = 120,
            .aliases = &.{ "lang:expressions", "lang:Expr" },
            .provenance = "langref",
        });
        const symbol = try self.graph.addNode(.{
            .id = "std.array_list.ArrayList.append",
            .kind = .symbol,
            .title = "append",
            .qualified_name = "std.array_list.ArrayList.append",
            .summary = "Appends an item.",
            .signature_text = "pub fn append(self: *Self, item: T) !void",
            .source_path = "std/array_list.zig",
            .source_line = 742,
            .aliases = &.{"std.ArrayList.append"},
            .provenance = "stdlib",
        });
        const example = try self.graph.addNode(.{
            .id = "ex:lang:Expression",
            .kind = .example,
            .title = "expression example",
            .body = "const x = 1 + 2;",
            .source_path = "example.zig",
        });
        // Deliberately without source_path so `validate` reports one issue
        // and the diagnostics summary gets a round trip.
        _ = try self.graph.addNode(.{
            .id = "note:orphan",
            .kind = .note,
            .title = "orphan note",
        });
        try self.graph.addEdge(section, symbol, .contains, 1.0, "langref nesting");
        try self.graph.addEdge(example, symbol, .example_of, 1.0, "doc caption");
        try self.graph.addEdge(section, example, .references, 0.5, "see example");
        try self.graph.addEdge(section, symbol, .references, 2.0, "aaa");
        try self.graph.validate();

        self.index = try index_mod.build(allocator, &self.graph);
        self.index_built = true;

        self.productions = try allocator.alloc(grammar_mod.Production, 2);
        self.productions_built = true;
        errdefer grammar_mod.free(allocator, self.productions);
        self.productions[0] = .{
            .name = try allocator.dupe(u8, "Expression"),
            .text = try allocator.dupe(u8, "Expression <- Term+"),
            .refs = try allocator.alloc([]const u8, 1),
        };
        self.productions[0].refs[0] = try allocator.dupe(u8, "Term");
        self.productions[1] = .{
            .name = try allocator.dupe(u8, "Term"),
            .text = try allocator.dupe(u8, "Term <- Number / \"*\" Term"),
            .refs = try allocator.alloc([]const u8, 2),
        };
        self.productions[1].refs[0] = try allocator.dupe(u8, "Number");
        self.productions[1].refs[1] = try allocator.dupe(u8, "Term");

        self.stats = .{
            .nodes = 4,
            .edges = 4,
            .declarations = 57,
            .examples = 21,
            .exclusions = 3,
            .unresolved = 2,
        };

        self.manifest.version = try allocator.dupe(u8, "0.17.1");
        self.manifest_built = true;
        // `Manifest.files` and `ast_by_kind` are `[]const` slices, so the
        // elements are built in a temporary and assigned as a whole.
        const files = try allocator.alloc(corpus.File, 2);
        files[0] = .{
            .path = try allocator.dupe(u8, "langref.html"),
            .url = try allocator.dupe(u8, "https://example.invalid/langref.html"),
            .bytes = 984603,
            .sha256 = try allocator.dupe(u8, "253e0d40c3bdecdec02b19f3e19fffcd0270b1197bf86662efff2a1536a01337"),
        };
        files[1] = .{
            .path = try allocator.dupe(u8, "sources.tar"),
            .url = try allocator.dupe(u8, "https://example.invalid/sources.tar"),
            .bytes = 17210039,
            .sha256 = try allocator.dupe(u8, "14dd4ebe11350a8a34112fc9ed2f9948f7d0005454eba5cea582cbc07761cb73"),
        };
        self.manifest.files = files;
        const kinds = try allocator.alloc(corpus.KindCount, 1);
        kinds[0] = .{
            .kind = try allocator.dupe(u8, "VarDecl"),
            .count = 1234,
        };
        self.manifest.counts.ast_by_kind = kinds;
        self.manifest.counts.headings = 900;
        self.manifest.counts.pre_blocks = 800;
        self.manifest.counts.grammar_rules = 272;
        self.manifest.counts.std_files = 538;
        self.manifest.counts.std_bytes = 17210039;
        self.manifest.counts.ast_candidates = 71479;
        self.manifest.counts.ast_roots = 20491;

        return self;
    }

    fn deinit(self: *Fixture) void {
        self.graph.deinit();
        if (self.index_built) self.index.deinit(self.allocator);
        if (self.productions_built) grammar_mod.free(self.allocator, self.productions);
        if (self.manifest_built) freeManifest(self.allocator, self.manifest);
        self.* = undefined;
    }

    fn artifact(self: *Fixture) Artifact {
        return .{
            .graph = &self.graph,
            .index = &self.index,
            .productions = self.productions,
            .stats = self.stats,
            .manifest = self.manifest,
        };
    }
};

// ---------------------------------------------------------------------------
// Test helpers for corruption cases.
// ---------------------------------------------------------------------------

/// Recomputes the footer SHA-256 over everything before the footer, so a
/// test can mutate payload bytes and still reach the deep structural and
/// semantic validation the checksum alone would otherwise mask.
fn reseed(bytes: []u8) void {
    var digest: [sha256_len]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes[0 .. bytes.len - sha256_len], &digest, .{});
    @memcpy(bytes[bytes.len - sha256_len ..], &digest);
}

fn putU8(bytes: []u8, pos: usize, value: u8) void {
    bytes[pos] = value;
}

fn putU16LE(bytes: []u8, pos: usize, value: u16) void {
    std.mem.writeInt(u16, bytes[pos..][0..2], value, .little);
}

fn putU32LE(bytes: []u8, pos: usize, value: u32) void {
    std.mem.writeInt(u32, bytes[pos..][0..4], value, .little);
}

fn putU64LE(bytes: []u8, pos: usize, value: u64) void {
    std.mem.writeInt(u64, bytes[pos..][0..8], value, .little);
}

/// Absolute offset of one encoded section within `bytes`, located through
/// the section directory.
fn sectionOffset(bytes: []const u8, id: SectionId) usize {
    const dir = parseDirectory(bytes) catch @panic("directory unreadable");
    for (section_ids, dir.sections) |candidate, span| {
        if (candidate == id) return @intCast(span.offset);
    }
    @panic("section not found");
}

/// Compares two optional strings by nullness and content; `expectEqual`
/// would compare slice pointers, which never match across a round trip.
fn expectOptionalString(want: ?[]const u8, got: ?[]const u8) !void {
    if (want == null and got == null) return;
    if (want == null or got == null) return error.TestExpectedEqual;
    try testing.expectEqualStrings(want.?, got.?);
}

// ---------------------------------------------------------------------------
// Round-trip tests.
// ---------------------------------------------------------------------------

test "zhg round trip preserves graph and index" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();

    const bytes = try encode(testing.allocator, &f.artifact());
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("ZHG1", bytes[0..4]);

    var decoded = try decode(testing.allocator, bytes);
    defer decoded.deinit();

    // Graph: node count, insertion order, and every field of every node.
    try testing.expectEqual(f.graph.nodes.items.len, decoded.graph.nodes.items.len);
    for (f.graph.nodes.items, decoded.graph.nodes.items) |want, got| {
        try testing.expectEqualStrings(want.id, got.id);
        try testing.expectEqual(want.kind, got.kind);
        try testing.expectEqualStrings(want.title, got.title);
        try expectOptionalString(want.qualified_name, got.qualified_name);
        try expectOptionalString(want.summary, got.summary);
        try expectOptionalString(want.body, got.body);
        try expectOptionalString(want.signature_text, got.signature_text);
        try expectOptionalString(want.source_url, got.source_url);
        try expectOptionalString(want.source_path, got.source_path);
        try testing.expectEqual(want.source_line, got.source_line);
        try expectOptionalString(want.provenance, got.provenance);
        try testing.expectEqual(want.aliases.len, got.aliases.len);
        for (want.aliases, got.aliases) |a, b| try testing.expectEqualStrings(a, b);
    }

    // Edges: the decoder re-inserts in file order, which is the encoder's
    // canonical `(src, kind, dst, evidence)` order.
    const sorted = try f.graph.sortedEdges();
    defer f.graph.allocator.free(sorted);
    try testing.expectEqual(sorted.len, decoded.graph.edges.items.len);
    for (sorted, decoded.graph.edges.items) |want, got| {
        try testing.expectEqual(want.src, got.src);
        try testing.expectEqual(want.dst, got.dst);
        try testing.expectEqual(want.kind, got.kind);
        try testing.expectEqual(want.weight, got.weight);
        try testing.expectEqualStrings(want.evidence, got.evidence);
    }

    // Diagnostics summary rebuilt by the decoder's own `validate`.
    try testing.expectEqual(f.graph.issues.items.len, decoded.graph.issues.items.len);
    for (f.graph.issues.items, decoded.graph.issues.items) |want, got| {
        try testing.expectEqualStrings(want.node_id, got.node_id);
        try testing.expectEqualStrings(want.message, got.message);
    }

    // Index: corpus statistics, lengths, terms, and postings.
    try testing.expectEqual(f.index.doc_count, decoded.index.doc_count);
    try testing.expectEqual(f.index.avg_length, decoded.index.avg_length);
    try testing.expectEqualSlices(f32, f.index.doc_lengths, decoded.index.doc_lengths);
    try testing.expectEqualSlices(index_mod.FieldLengths, f.index.field_lengths, decoded.index.field_lengths);
    try testing.expectEqual(f.index.terms.len, decoded.index.terms.len);
    for (f.index.terms, decoded.index.terms) |want, got| {
        try testing.expectEqualStrings(want.term, got.term);
        try testing.expectEqual(want.postings.len, got.postings.len);
        for (want.postings, got.postings) |wp, gp| {
            try testing.expectEqual(wp.node, gp.node);
            try testing.expectEqual(wp.field_mask, gp.field_mask);
            try testing.expectEqual(wp.tf, gp.tf);
        }
    }

    // Grammar productions.
    try testing.expectEqual(f.productions.len, decoded.productions.len);
    for (f.productions, decoded.productions) |want, got| {
        try testing.expectEqualStrings(want.name, got.name);
        try testing.expectEqualStrings(want.text, got.text);
        try testing.expectEqual(want.refs.len, got.refs.len);
        for (want.refs, got.refs) |a, b| try testing.expectEqualStrings(a, b);
    }

    // Stats and manifest.
    try testing.expectEqual(f.stats.nodes, decoded.stats.nodes);
    try testing.expectEqual(f.stats.edges, decoded.stats.edges);
    try testing.expectEqual(f.stats.declarations, decoded.stats.declarations);
    try testing.expectEqual(f.stats.examples, decoded.stats.examples);
    try testing.expectEqual(f.stats.exclusions, decoded.stats.exclusions);
    try testing.expectEqual(f.stats.unresolved, decoded.stats.unresolved);
    try testing.expectEqualStrings(f.manifest.version, decoded.manifest.version);
    try testing.expectEqual(f.manifest.files.len, decoded.manifest.files.len);
    for (f.manifest.files, decoded.manifest.files) |want, got| {
        try testing.expectEqualStrings(want.path, got.path);
        try testing.expectEqualStrings(want.url, got.url);
        try testing.expectEqual(want.bytes, got.bytes);
        try testing.expectEqualStrings(want.sha256, got.sha256);
    }
    try testing.expectEqual(f.manifest.counts.headings, decoded.manifest.counts.headings);
    try testing.expectEqual(f.manifest.counts.pre_blocks, decoded.manifest.counts.pre_blocks);
    try testing.expectEqual(f.manifest.counts.grammar_rules, decoded.manifest.counts.grammar_rules);
    try testing.expectEqual(f.manifest.counts.std_files, decoded.manifest.counts.std_files);
    try testing.expectEqual(f.manifest.counts.std_bytes, decoded.manifest.counts.std_bytes);
    try testing.expectEqual(f.manifest.counts.ast_candidates, decoded.manifest.counts.ast_candidates);
    try testing.expectEqual(f.manifest.counts.ast_roots, decoded.manifest.counts.ast_roots);
    try testing.expectEqual(f.manifest.counts.ast_by_kind.len, decoded.manifest.counts.ast_by_kind.len);
    for (f.manifest.counts.ast_by_kind, decoded.manifest.counts.ast_by_kind) |want, got| {
        try testing.expectEqualStrings(want.kind, got.kind);
        try testing.expectEqual(want.count, got.count);
    }
}

test "zhg corrupt checksum is rejected" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const bytes = try encode(testing.allocator, &f.artifact());
    defer testing.allocator.free(bytes);
    bytes[bytes.len - 1] ^= 0xff;
    try testing.expectError(error.ChecksumMismatch, decode(testing.allocator, bytes));
}

test "zhg empty artifact round trips" {
    var g = graph_mod.Graph.init(testing.allocator);
    defer g.deinit();
    const empty = Artifact{
        .graph = &g,
        .index = &index_mod.Index{ .terms = &.{}, .doc_lengths = &.{}, .field_lengths = &.{}, .doc_count = 0, .avg_length = 0.0 },
        .productions = &.{},
        .stats = .{ .nodes = 0, .edges = 0, .declarations = 0, .examples = 0, .exclusions = 0, .unresolved = 0 },
        .manifest = .{ .version = "", .files = &.{}, .counts = .{
            .headings = 0,
            .pre_blocks = 0,
            .grammar_rules = 0,
            .std_files = 0,
            .std_bytes = 0,
            .ast_candidates = 0,
            .ast_roots = 0,
            .ast_by_kind = &.{},
        } },
    };
    const bytes = try encode(testing.allocator, &empty);
    defer testing.allocator.free(bytes);
    var decoded = try decode(testing.allocator, bytes);
    defer decoded.deinit();
    try testing.expectEqual(@as(usize, 0), decoded.graph.nodes.items.len);
    try testing.expectEqual(@as(usize, 0), decoded.graph.edges.items.len);
    try testing.expectEqual(@as(u32, 0), decoded.index.doc_count);
    try testing.expectEqual(@as(usize, 0), decoded.index.terms.len);
    try testing.expectEqual(@as(usize, 0), decoded.productions.len);
    try testing.expectEqualStrings("", decoded.manifest.version);
}

test "zhg encode is deterministic" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const a = try encode(testing.allocator, &f.artifact());
    defer testing.allocator.free(a);
    const b = try encode(testing.allocator, &f.artifact());
    defer testing.allocator.free(b);
    try testing.expectEqualSlices(u8, a, b);
}

test "zhg decoded artifact re-encodes byte-identically" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const bytes = try encode(testing.allocator, &f.artifact());
    defer testing.allocator.free(bytes);

    var decoded = try decode(testing.allocator, bytes);
    defer decoded.deinit();
    const round_two = Artifact{
        .graph = &decoded.graph,
        .index = &decoded.index,
        .productions = decoded.productions,
        .stats = decoded.stats,
        .manifest = decoded.manifest,
    };
    const again = try encode(testing.allocator, &round_two);
    defer testing.allocator.free(again);
    try testing.expectEqualSlices(u8, bytes, again);
}

// ---------------------------------------------------------------------------
// Header validation tests.
// ---------------------------------------------------------------------------

test "zhg validate returns the header" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const bytes = try encode(testing.allocator, &f.artifact());
    defer testing.allocator.free(bytes);
    const header = try validate(bytes);
    try testing.expectEqual(@as(u16, 1), header.format_version);
    try testing.expectEqualStrings("0.17.1", header.corpus_version);
    try testing.expectEqual(@as(u32, 0), header.flags);
    try testing.expectEqual(@as(u32, section_ids.len), header.section_count);
}

test "zhg validate rejects bad magic" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const bytes = try encode(testing.allocator, &f.artifact());
    defer testing.allocator.free(bytes);
    bytes[0] = 'X';
    try testing.expectError(error.BadMagic, validate(bytes));
}

test "zhg validate rejects a corrupt checksum" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const bytes = try encode(testing.allocator, &f.artifact());
    defer testing.allocator.free(bytes);
    bytes[bytes.len - 1] ^= 0xff;
    try testing.expectError(error.ChecksumMismatch, validate(bytes));
}

test "zhg unsupported format version is rejected" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const bytes = try encode(testing.allocator, &f.artifact());
    defer testing.allocator.free(bytes);
    putU16LE(bytes, 4, 2);
    try testing.expectError(error.UnsupportedVersion, decode(testing.allocator, bytes));
}

// ---------------------------------------------------------------------------
// Bounds and structural corruption tests.
// ---------------------------------------------------------------------------

test "zhg truncated input is rejected" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const bytes = try encode(testing.allocator, &f.artifact());
    defer testing.allocator.free(bytes);
    try testing.expectError(error.Truncated, decode(testing.allocator, bytes[0..8]));
    try testing.expectError(error.Truncated, decode(testing.allocator, bytes[0..0]));
}

test "zhg truncated payload is rejected" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const bytes = try encode(testing.allocator, &f.artifact());
    defer testing.allocator.free(bytes);
    // The footer still claims the original payload length, which the
    // shortened file cannot supply.
    try testing.expectError(error.Truncated, decode(testing.allocator, bytes[0 .. bytes.len - 20]));
}

test "zhg overlapping sections are rejected" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const bytes = try encode(testing.allocator, &f.artifact());
    defer testing.allocator.free(bytes);
    // Point the second section one byte inside the first section's range.
    const dir = parseDirectory(bytes) catch unreachable;
    const first = dir.sections[0];
    const dir_start = header_len(bytes);
    const entry_pos = dir_start + dir_entry_len + 2; // entry 1, past its id
    putU64LE(bytes, entry_pos, first.offset + first.size - 1);
    reseed(bytes);
    try testing.expectError(error.BadSection, decode(testing.allocator, bytes));
}

test "zhg oversized section count is rejected before allocation" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const bytes = try encode(testing.allocator, &f.artifact());
    defer testing.allocator.free(bytes);
    // Claim 4 billion node records inside a section that cannot hold one.
    putU32LE(bytes, sectionOffset(bytes, .nodes), 0xFFFF_FFFF);
    reseed(bytes);
    try testing.expectError(error.Truncated, decode(testing.allocator, bytes));
}

test "zhg out-of-range string index is rejected" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const bytes = try encode(testing.allocator, &f.artifact());
    defer testing.allocator.free(bytes);
    // First node record: the id string index is the first field after the
    // section's record count.
    putU32LE(bytes, sectionOffset(bytes, .nodes) + 4, no_string);
    reseed(bytes);
    try testing.expectError(error.InvalidData, decode(testing.allocator, bytes));
}

test "zhg out-of-range edge endpoint is rejected" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const bytes = try encode(testing.allocator, &f.artifact());
    defer testing.allocator.free(bytes);
    // First edge record: src comes first, after the edge count.
    putU32LE(bytes, sectionOffset(bytes, .edges) + 4, 9999);
    reseed(bytes);
    try testing.expectError(error.InvalidData, decode(testing.allocator, bytes));
}

test "zhg invalid node kind is rejected" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const bytes = try encode(testing.allocator, &f.artifact());
    defer testing.allocator.free(bytes);
    // First node record: id (4 bytes), then the kind byte.
    putU8(bytes, sectionOffset(bytes, .nodes) + 8, 200);
    reseed(bytes);
    try testing.expectError(error.InvalidData, decode(testing.allocator, bytes));
}

test "zhg inconsistent adjacency is rejected" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    const bytes = try encode(testing.allocator, &f.artifact());
    defer testing.allocator.free(bytes);
    const adj_start = sectionOffset(bytes, .adjacency);
    const node_count = std.mem.readInt(u32, bytes[adj_start..][0..4], .little);
    const edge_count = std.mem.readInt(u32, bytes[sectionOffset(bytes, .edges)..][0..4], .little);
    // The incoming-adjacency offset table must end at the edge count.
    const last_in_offset_pos = adj_start + 4 + (node_count + 1) * 4 + edge_count * 4 + node_count * 4;
    putU32LE(bytes, last_in_offset_pos, edge_count + 1);
    reseed(bytes);
    try testing.expectError(error.InvalidData, decode(testing.allocator, bytes));
}

// ---------------------------------------------------------------------------
// JSONL and JSON report tests.
// ---------------------------------------------------------------------------

const JsonNodeLine = struct {
    type: []const u8,
    id: []const u8,
    kind: []const u8,
    title: []const u8,
    qualified_name: ?[]const u8,
    summary: ?[]const u8,
    body: ?[]const u8,
    signature_text: ?[]const u8,
    source_url: ?[]const u8,
    source_path: ?[]const u8,
    source_line: ?u32,
    aliases: [][]const u8,
    provenance: ?[]const u8,
};

const JsonEdgeLine = struct {
    type: []const u8,
    src: []const u8,
    dst: []const u8,
    kind: []const u8,
    weight: f32,
    evidence: []const u8,
};

test "zhg jsonl writes one object per node and edge in canonical order" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try report.writeJsonl(&out.writer, &f.graph);

    var lines = std.mem.splitScalar(u8, out.written(), '\n');
    // Nodes first, in insertion order.
    const line0 = (lines.next() orelse return error.TestUnexpectedResult);
    const n0 = try std.json.parseFromSlice(JsonNodeLine, testing.allocator, line0, .{ .allocate = .alloc_always });
    defer n0.deinit();
    try testing.expectEqualStrings("node", n0.value.type);
    try testing.expectEqualStrings("lang:Expression", n0.value.id);
    try testing.expectEqualStrings("section", n0.value.kind);
    try testing.expectEqualStrings("He said \"hi\"\nsecond line", n0.value.summary.?);
    try testing.expectEqual(@as(?u32, 120), n0.value.source_line);
    try testing.expectEqual(@as(usize, 2), n0.value.aliases.len);

    const line1 = (lines.next() orelse return error.TestUnexpectedResult);
    const n1 = try std.json.parseFromSlice(JsonNodeLine, testing.allocator, line1, .{ .allocate = .alloc_always });
    defer n1.deinit();
    try testing.expectEqualStrings("std.array_list.ArrayList.append", n1.value.id);

    const line2 = (lines.next() orelse return error.TestUnexpectedResult);
    const n2 = try std.json.parseFromSlice(JsonNodeLine, testing.allocator, line2, .{ .allocate = .alloc_always });
    defer n2.deinit();
    try testing.expectEqualStrings("ex:lang:Expression", n2.value.id);

    const line3 = (lines.next() orelse return error.TestUnexpectedResult);
    const n3 = try std.json.parseFromSlice(JsonNodeLine, testing.allocator, line3, .{ .allocate = .alloc_always });
    defer n3.deinit();
    try testing.expectEqualStrings("note:orphan", n3.value.id);
    try testing.expectEqual(@as(usize, 0), n3.value.aliases.len);

    // Then edges, in the canonical `(src, kind, dst, evidence)` order.
    const expected_edges = [_]struct { src: []const u8, kind: []const u8, evidence: []const u8 }{
        .{ .src = "lang:Expression", .kind = "contains", .evidence = "langref nesting" },
        .{ .src = "lang:Expression", .kind = "references", .evidence = "aaa" },
        .{ .src = "lang:Expression", .kind = "references", .evidence = "see example" },
        .{ .src = "ex:lang:Expression", .kind = "example_of", .evidence = "doc caption" },
    };
    for (expected_edges) |expected| {
        const line = (lines.next() orelse return error.TestUnexpectedResult);
        var parsed = try std.json.parseFromSlice(JsonEdgeLine, testing.allocator, line, .{ .allocate = .alloc_always });
        defer parsed.deinit();
        try testing.expectEqualStrings("edge", parsed.value.type);
        try testing.expectEqualStrings(expected.src, parsed.value.src);
        try testing.expectEqualStrings(expected.kind, parsed.value.kind);
        try testing.expectEqualStrings(expected.evidence, parsed.value.evidence);
    }
    // Nothing after the edges but the final newline.
    try testing.expectEqualStrings("", lines.rest());
}

test "zhg json report includes stats, diagnostics, and hashes" {
    var f = try Fixture.init(testing.allocator);
    defer f.deinit();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try report.writeJsonReport(&out.writer, &f.artifact(), &.{});

    const Report = struct {
        format: []const u8,
        report_version: u32,
        corpus_version: []const u8,
        stats: struct {
            nodes: u64,
            edges: u64,
            declarations: u64,
            examples: u64,
            exclusions: u64,
            unresolved: u64,
        },
        counts: struct {
            nodes: u64,
            edges: u64,
            terms: u64,
            productions: u64,
            diagnostics: u64,
        },
        diagnostics: []struct { node_id: []const u8, message: []const u8 },
        manifest: struct {
            version: []const u8,
            files: []struct { path: []const u8, url: []const u8, bytes: u64, sha256: []const u8 },
            counts: struct {
                headings: u32,
                pre_blocks: u32,
                grammar_rules: u32,
                std_files: u32,
                std_bytes: u64,
                ast_candidates: u32,
                ast_roots: u32,
                ast_by_kind: []struct { kind: []const u8, count: u32 },
            },
        },
    };
    var parsed = try std.json.parseFromSlice(
        Report,
        testing.allocator,
        out.written(),
        .{ .allocate = .alloc_always, .ignore_unknown_fields = true },
    );
    defer parsed.deinit();

    try testing.expectEqualStrings("zighow-report", parsed.value.format);
    try testing.expectEqual(@as(u32, 1), parsed.value.report_version);
    try testing.expectEqualStrings("0.17.1", parsed.value.corpus_version);
    try testing.expectEqual(@as(u64, 4), parsed.value.stats.nodes);
    try testing.expectEqual(@as(u64, 4), parsed.value.stats.edges);
    try testing.expectEqual(@as(u64, 2), parsed.value.stats.unresolved);
    try testing.expectEqual(@as(u64, 4), parsed.value.counts.nodes);
    try testing.expectEqual(@as(u64, 4), parsed.value.counts.edges);
    try testing.expectEqual(@as(u64, 2), parsed.value.counts.productions);
    try testing.expect(parsed.value.counts.terms > 0);
    try testing.expectEqual(@as(u64, 1), parsed.value.counts.diagnostics);
    try testing.expectEqual(@as(usize, 1), parsed.value.diagnostics.len);
    try testing.expectEqualStrings("note:orphan", parsed.value.diagnostics[0].node_id);
    try testing.expectEqualStrings("0.17.1", parsed.value.manifest.version);
    try testing.expectEqual(@as(usize, 2), parsed.value.manifest.files.len);
    try testing.expectEqualStrings(
        "253e0d40c3bdecdec02b19f3e19fffcd0270b1197bf86662efff2a1536a01337",
        parsed.value.manifest.files[0].sha256,
    );
    try testing.expectEqual(@as(u64, 17210039), parsed.value.manifest.counts.std_bytes);
    try testing.expectEqual(@as(usize, 1), parsed.value.manifest.counts.ast_by_kind.len);
}
