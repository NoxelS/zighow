//! Phase 2 search module: human and JSON rendering.
//!
//! `writeHuman`/`writeJson` render a `SearchResponse`; the `write*Explanation*`,
//! `write*Neighbors*`, and `write*Path*` pairs render the three graph views.
//! Nothing here parses CLI arguments or probes the operating system: colour is
//! an explicit `Color` parameter, so the caller owns the decision and a test
//! writer never receives ANSI escapes.

const std = @import("std");
const zhg = @import("zhg");
const graph = zhg.graph;
const index = zhg.index;
const query = @import("query.zig");
const engine_mod = @import("engine.zig");
const explore = @import("explore.zig");

const Engine = engine_mod.Engine;
const SearchResponse = engine_mod.SearchResponse;

/// ANSI colouring is opt-in through an explicit parameter, never inferred from
/// the writer or the environment.
pub const Color = enum { never, always };

pub const HumanOptions = struct {
    explain: bool = false,
    color: Color = .never,
};

pub const JsonOptions = struct {
    mode: query.Mode = .auto,
};

/// `index.Field` wire order; `matched_fields` names follow this order.
const field_names = [_][]const u8{
    "title",
    "qualified_name",
    "alias",
    "summary",
    "body",
    "code",
};

/// Writes one human-readable hit list. `explain` appends score components and
/// matched field names; colour stays off.
pub fn writeHuman(w: *std.Io.Writer, engine: *const Engine, r: *const SearchResponse, explain: bool) !void {
    try writeHumanWith(w, engine, r, .{ .explain = explain });
}

pub fn writeHumanWith(w: *std.Io.Writer, engine: *const Engine, r: *const SearchResponse, opts: HumanOptions) !void {
    for (r.hits, 0..) |hit, i| {
        if (i != 0) try w.writeByte('\n');
        try writeHitHuman(w, engine, &hit, opts);
    }
}

/// Writes the stable search envelope as one JSON object plus a trailing
/// newline.
pub fn writeJson(w: *std.Io.Writer, engine: *const Engine, r: *const SearchResponse) !void {
    try writeJsonWith(w, engine, r, .{});
}

pub fn writeJsonWith(w: *std.Io.Writer, engine: *const Engine, r: *const SearchResponse, opts: JsonOptions) !void {
    try w.writeAll("{\"query\":");
    try writeJsonString(w, r.query.raw);
    try w.writeAll(",\"class\":");
    try writeJsonString(w, @tagName(r.query.class));
    try w.writeAll(",\"mode\":");
    try writeJsonString(w, @tagName(opts.mode));
    try w.print(",\"total\":{d},\"hits\":[", .{r.hits.len});
    for (r.hits, 0..) |hit, i| {
        if (i != 0) try w.writeByte(',');
        try writeHitJson(w, engine, &hit);
    }
    try w.writeAll("]}\n");
}

pub fn writeExplanationHuman(w: *std.Io.Writer, engine: *const Engine, e: *const explore.Explanation, color: Color) !void {
    const n = engine_mod.node(engine, e.node);
    if (color == .always) {
        try w.print("\x1b[1m{s}\x1b[0m  ({s})\n", .{ n.id, @tagName(n.kind) });
    } else {
        try w.print("{s}  ({s})\n", .{ n.id, @tagName(n.kind) });
    }
    try w.print("  title: {s}\n", .{n.title});
    if (n.signature_text) |signature| {
        try w.writeAll("  signature: ");
        try writeInline(w, signature);
        try w.writeByte('\n');
    }
    if (n.summary) |summary| {
        try w.writeAll("  summary: ");
        try writeInline(w, summary);
        try w.writeByte('\n');
    }
    try writeSourceHuman(w, n, "  ");
    if (n.aliases.len != 0) {
        try w.writeAll("  aliases:");
        for (n.aliases) |alias| try w.print(" {s}", .{alias});
        try w.writeByte('\n');
    }
    try writeNodeListHuman(w, engine, "members", e.members);
    try writeNodeListHuman(w, engine, "examples", e.examples);
    try writeNodeListHuman(w, engine, "docs", e.docs);
    try writeNodeListHuman(w, engine, "guidance", e.guidance);
}

pub fn writeExplanationJson(w: *std.Io.Writer, engine: *const Engine, e: *const explore.Explanation) !void {
    const n = engine_mod.node(engine, e.node);
    try w.writeAll("{\"id\":");
    try writeJsonString(w, n.id);
    try w.writeAll(",\"kind\":");
    try writeJsonString(w, @tagName(n.kind));
    try w.writeAll(",\"title\":");
    try writeJsonString(w, n.title);
    try w.writeAll(",\"signature\":");
    try writeJsonOptionalString(w, n.signature_text);
    try w.writeAll(",\"summary\":");
    try writeJsonOptionalString(w, n.summary);
    try writeSourceJson(w, n);
    try w.writeAll(",\"aliases\":[");
    for (n.aliases, 0..) |alias, i| {
        if (i != 0) try w.writeByte(',');
        try writeJsonString(w, alias);
    }
    try w.writeByte(']');
    try writeNodeListJson(w, engine, "members", e.members);
    try writeNodeListJson(w, engine, "examples", e.examples);
    try writeNodeListJson(w, engine, "docs", e.docs);
    try writeNodeListJson(w, engine, "guidance", e.guidance);
    try w.writeAll("}\n");
}

pub fn writeNeighborsHuman(w: *std.Io.Writer, engine: *const Engine, id: []const u8, list: []const explore.Neighbor, color: Color) !void {
    if (color == .always) {
        try w.print("neighbors of \x1b[1m{s}\x1b[0m ({d})\n", .{ id, list.len });
    } else {
        try w.print("neighbors of {s} ({d})\n", .{ id, list.len });
    }
    if (list.len == 0) {
        try w.writeAll("  no neighbours\n");
        return;
    }
    for (list) |neighbor| {
        const other = engine_mod.node(engine, neighbor.node);
        try w.print(
            "  depth {d}  {s}  {s}  {s}  weight {d:.3}",
            .{
                neighbor.depth,
                if (neighbor.outgoing) "outgoing" else "incoming",
                @tagName(neighbor.kind),
                other.id,
                neighbor.weight,
            },
        );
        if (neighbor.evidence.len != 0) try w.print("  {s}", .{neighbor.evidence});
        try w.writeByte('\n');
    }
}

pub fn writeNeighborsJson(w: *std.Io.Writer, engine: *const Engine, id: []const u8, list: []const explore.Neighbor) !void {
    try w.writeAll("{\"id\":");
    try writeJsonString(w, id);
    try w.writeAll(",\"neighbors\":[");
    for (list, 0..) |neighbor, i| {
        if (i != 0) try w.writeByte(',');
        try w.writeAll("{\"id\":");
        try writeJsonString(w, engine_mod.node(engine, neighbor.node).id);
        try w.writeAll(",\"kind\":");
        try writeJsonString(w, @tagName(neighbor.kind));
        try w.print(",\"depth\":{d},\"direction\":", .{neighbor.depth});
        try writeJsonString(w, if (neighbor.outgoing) "outgoing" else "incoming");
        try w.print(",\"weight\":{f},\"evidence\":", .{std.json.fmt(neighbor.weight, .{})});
        try writeJsonString(w, neighbor.evidence);
        try w.writeByte('}');
    }
    try w.writeAll("]}\n");
}

pub fn writePathHuman(
    w: *std.Io.Writer,
    engine: *const Engine,
    from_id: []const u8,
    to_id: []const u8,
    p: ?*const explore.Path,
    max_depth: u8,
    color: Color,
) !void {
    const found = p orelse {
        try w.print("no path from {s} to {s} within {d} hops\n", .{ from_id, to_id, max_depth });
        return;
    };
    const hops = found.nodes.len - 1;
    if (color == .always) {
        try w.print("\x1b[1m{s}\x1b[0m -> \x1b[1m{s}\x1b[0m ({d} hops)\n", .{ from_id, to_id, hops });
    } else {
        try w.print("{s} -> {s} ({d} hops)\n", .{ from_id, to_id, hops });
    }
    for (0..hops) |i| {
        try w.print("  {s} -[{s}]-> {s}\n", .{
            engine_mod.node(engine, found.nodes[i]).id,
            @tagName(found.kinds[i]),
            engine_mod.node(engine, found.nodes[i + 1]).id,
        });
    }
}

pub fn writePathJson(
    w: *std.Io.Writer,
    engine: *const Engine,
    from_id: []const u8,
    to_id: []const u8,
    p: ?*const explore.Path,
) !void {
    try w.writeAll("{\"from\":");
    try writeJsonString(w, from_id);
    try w.writeAll(",\"to\":");
    try writeJsonString(w, to_id);
    if (p) |found| {
        try w.writeAll(",\"found\":true,\"hops\":[");
        for (0..found.nodes.len - 1) |i| {
            if (i != 0) try w.writeByte(',');
            try w.writeAll("{\"from\":");
            try writeJsonString(w, engine_mod.node(engine, found.nodes[i]).id);
            try w.writeAll(",\"to\":");
            try writeJsonString(w, engine_mod.node(engine, found.nodes[i + 1]).id);
            try w.writeAll(",\"kind\":");
            try writeJsonString(w, @tagName(found.kinds[i]));
            try w.writeByte('}');
        }
        try w.writeAll("]}\n");
    } else {
        try w.writeAll(",\"found\":false,\"hops\":[]}\n");
    }
}

// ---------------------------------------------------------------------------
// Shared rendering helpers
// ---------------------------------------------------------------------------

/// Writes `text` on one line: embedded tabs and newlines become spaces so a
/// human hit keeps its indentation and one field per line.
fn writeInline(w: *std.Io.Writer, text: []const u8) !void {
    for (text) |c| {
        try w.writeByte(switch (c) {
            '\n', '\r', '\t' => ' ',
            else => c,
        });
    }
}

fn writeJsonString(w: *std.Io.Writer, value: []const u8) !void {
    try w.print("{f}", .{std.json.fmt(value, .{})});
}

fn writeJsonOptionalString(w: *std.Io.Writer, value: ?[]const u8) !void {
    if (value) |text| {
        try writeJsonString(w, text);
    } else {
        try w.writeAll("null");
    }
}

fn writeSourceJson(w: *std.Io.Writer, n: *const graph.Node) !void {
    try w.writeAll(",\"source\":{\"path\":");
    try writeJsonOptionalString(w, n.source_path);
    try w.writeAll(",\"line\":");
    if (n.source_line) |line| try w.print("{d}", .{line}) else try w.writeAll("null");
    try w.writeAll(",\"url\":");
    try writeJsonOptionalString(w, n.source_url);
    try w.writeByte('}');
}

fn writeSourceHuman(w: *std.Io.Writer, n: *const graph.Node, indent: []const u8) !void {
    if (n.source_path) |path| {
        if (n.source_line) |line| {
            try w.print("{s}{s}:{d}\n", .{ indent, path, line });
        } else {
            try w.print("{s}{s}\n", .{ indent, path });
        }
    }
}

/// Matched field names in `index.Field` wire order.
fn matchedFieldNames(mask: u8, buf: *[6][]const u8) []const []const u8 {
    var count: usize = 0;
    for (field_names, 0..) |name, bit| {
        if (mask & (@as(u8, 1) << @intCast(bit)) != 0) {
            buf[count] = name;
            count += 1;
        }
    }
    return buf[0..count];
}

fn writeHitHuman(w: *std.Io.Writer, engine: *const Engine, hit: *const engine_mod.Hit, opts: HumanOptions) !void {
    const n = engine_mod.node(engine, hit.node);
    if (opts.color == .always) {
        try w.print("\x1b[1m{s}\x1b[0m  ({s})  score {d:.3}\n", .{ n.id, @tagName(n.kind), hit.score });
    } else {
        try w.print("{s}  ({s})  score {d:.3}\n", .{ n.id, @tagName(n.kind), hit.score });
    }
    if (n.signature_text) |signature| {
        try w.writeAll("  ");
        try writeInline(w, signature);
        try w.writeByte('\n');
    } else if (n.summary) |summary| {
        try w.writeAll("  ");
        try writeInline(w, summary);
        try w.writeByte('\n');
    }
    try writeSourceHuman(w, n, "  ");
    if (hit.snippet.len != 0) {
        try w.writeAll("  \"");
        try writeInline(w, hit.snippet);
        try w.writeAll("\"\n");
    }
    // Assembly collapses example hits into their owner: surface the count and
    // the representative example in human output only. JSON stays frozen.
    if (hit.example_count != 0) {
        try w.print("  examples: {d}", .{hit.example_count});
        if (hit.example_node) |example| {
            try w.print("  representative: {s}", .{engine_mod.node(engine, example).id});
        }
        try w.writeByte('\n');
    }
    var rel_buf: [3]Relationship = undefined;
    for (topRelationships(engine, hit.node, &rel_buf)) |rel| {
        try w.print("  {s} {s} {s}\n", .{
            @tagName(rel.kind),
            if (rel.outgoing) "->" else "<-",
            engine_mod.node(engine, rel.other).id,
        });
    }
    if (opts.explain) {
        var names_buf: [6][]const u8 = undefined;
        const names = matchedFieldNames(hit.matched_fields, &names_buf);
        try w.print(
            "  explain: bm25 {d:.3}  routing {d:.3}  exact {d:.3}  phrase {d:.3}  coverage {d:.3}  collapsed {d:.3}  exact {s}  matched_fields",
            .{
                hit.bm25_score,
                hit.routing_boost,
                hit.exact_boost,
                hit.phrase_boost,
                hit.coverage_boost,
                hit.collapsed_boost,
                if (hit.exact) "yes" else "no",
            },
        );
        if (names.len == 0) {
            try w.writeAll(" none");
        } else {
            for (names, 0..) |name, i| {
                if (i != 0) try w.writeByte(',');
                try w.print(" {s}", .{name});
            }
        }
        try w.writeByte('\n');
    }
}

fn writeHitJson(w: *std.Io.Writer, engine: *const Engine, hit: *const engine_mod.Hit) !void {
    const n = engine_mod.node(engine, hit.node);
    try w.writeAll("{\"id\":");
    try writeJsonString(w, n.id);
    try w.writeAll(",\"kind\":");
    try writeJsonString(w, @tagName(n.kind));
    try w.writeAll(",\"title\":");
    try writeJsonString(w, n.title);
    try w.print(",\"score\":{f}", .{std.json.fmt(hit.score, .{})});
    try w.print(",\"exact\":{s}", .{if (hit.exact) "true" else "false"});
    try w.writeAll(",\"matched_fields\":[");
    var names_buf: [6][]const u8 = undefined;
    for (matchedFieldNames(hit.matched_fields, &names_buf), 0..) |name, i| {
        if (i != 0) try w.writeByte(',');
        try writeJsonString(w, name);
    }
    try w.writeByte(']');
    try writeSourceJson(w, n);
    try w.writeAll(",\"snippet\":");
    try writeJsonString(w, hit.snippet);
    try w.writeAll(",\"aliases\":[");
    for (n.aliases, 0..) |alias, i| {
        if (i != 0) try w.writeByte(',');
        try writeJsonString(w, alias);
    }
    try w.writeAll("]}");
}

fn writeNodeListHuman(w: *std.Io.Writer, engine: *const Engine, label: []const u8, nodes: []const u32) !void {
    if (nodes.len == 0) return;
    try w.print("  {s}:", .{label});
    for (nodes) |node| try w.print(" {s}", .{engine_mod.node(engine, node).id});
    try w.writeByte('\n');
}

fn writeNodeListJson(w: *std.Io.Writer, engine: *const Engine, label: []const u8, nodes: []const u32) !void {
    try w.writeAll(",\"");
    try w.writeAll(label);
    try w.writeAll("\":[");
    for (nodes, 0..) |node, i| {
        if (i != 0) try w.writeByte(',');
        try writeJsonString(w, engine_mod.node(engine, node).id);
    }
    try w.writeByte(']');
}

const Relationship = struct {
    kind: graph.EdgeKind,
    other: u32,
    outgoing: bool,
};

fn relationshipLess(a: Relationship, b: Relationship) bool {
    if (a.outgoing != b.outgoing) return a.outgoing;
    const a_kind = @backingInt(a.kind);
    const b_kind = @backingInt(b.kind);
    if (a_kind != b_kind) return a_kind < b_kind;
    return a.other < b.other;
}

/// The three relationships a human hit shows: outgoing edges first, then by
/// edge-kind wire order, then by neighbour index — deterministic without
/// sorting the whole edge array.
fn topRelationships(engine: *const Engine, node: u32, buf: *[3]Relationship) []const Relationship {
    var count: usize = 0;
    for (engine.decoded.graph.edges.items) |edge| {
        var rel: Relationship = undefined;
        if (edge.src == node) {
            rel = .{ .kind = edge.kind, .other = edge.dst, .outgoing = true };
        } else if (edge.dst == node) {
            rel = .{ .kind = edge.kind, .other = edge.src, .outgoing = false };
        } else {
            continue;
        }
        if (rel.other == node) continue;
        if (count < 3) {
            var pos = count;
            while (pos > 0 and relationshipLess(rel, buf[pos - 1])) : (pos -= 1) buf[pos] = buf[pos - 1];
            buf[pos] = rel;
            count += 1;
        } else if (relationshipLess(rel, buf[2])) {
            var pos: usize = 2;
            while (pos > 0 and relationshipLess(rel, buf[pos - 1])) : (pos -= 1) buf[pos] = buf[pos - 1];
            buf[pos] = rel;
        }
    }
    return buf[0..count];
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

/// A decoded artifact with two nodes and one edge: enough for every renderer.
fn encodeFixture(allocator: std.mem.Allocator) ![]const u8 {
    var g = graph.Graph.init(allocator);
    defer g.deinit();
    _ = try g.addNode(.{
        .id = "std.ArrayList",
        .kind = .symbol,
        .title = "ArrayList",
        .qualified_name = "std.ArrayList",
        .summary = "A contiguous growable array type.",
        .signature_text = "pub fn ArrayList(comptime T: type) type",
        .source_path = "lib/std/array_list.zig",
        .source_line = 1,
        .aliases = &.{"std.array_list.ArrayList"},
    });
    _ = try g.addNode(.{
        .id = "lang:Optionals",
        .kind = .section,
        .title = "Optionals",
        .summary = "Null safety through optional types.",
        .source_path = "doc/langref.html",
        .source_line = 10,
    });
    _ = try g.addNode(.{
        .id = "std.ArrayListUnmanaged",
        .kind = .symbol,
        .title = "ArrayListUnmanaged",
        .source_path = "lib/std/array_list.zig",
        .source_line = 300,
    });
    try g.addEdge(0, 1, .member_of, 1.0, "module membership");
    try g.addEdge(2, 0, .see_also, 0.5, "cross reference");

    var idx = try index.build(allocator, &g);
    defer idx.deinit(allocator);

    const artifact = zhg.Artifact{
        .graph = &g,
        .index = &idx,
        .productions = &.{},
        .stats = .{
            .nodes = 3,
            .edges = 2,
            .declarations = 0,
            .examples = 0,
            .exclusions = 0,
            .unresolved = 0,
        },
        .manifest = .{
            .version = "0.17.1",
            .files = &.{},
            .counts = .{
                .headings = 0,
                .pre_blocks = 0,
                .grammar_rules = 0,
                .std_files = 0,
                .std_bytes = 0,
            },
        },
    };
    return zhg.encode(allocator, &artifact);
}

fn testResponse(allocator: std.mem.Allocator) !SearchResponse {
    const hits = try allocator.alloc(engine_mod.Hit, 1);
    hits[0] = .{
        .node = 0,
        .score = 9.5,
        .exact = false,
        .matched_fields = index.fieldBit(.title) | index.fieldBit(.summary),
        .snippet = "A contiguous growable array type.",
    };
    return .{
        .allocator = allocator,
        .query = .{
            .raw = "growable array",
            .terms = &[_][]const u8{ "growable", "array" },
            .quoted = null,
            .class = .natural_language,
        },
        .hits = hits,
    };
}

fn freeTestResponse(response: *SearchResponse) void {
    response.allocator.free(response.hits);
}

const JsonSource = struct {
    path: ?[]const u8 = null,
    line: ?u32 = null,
    url: ?[]const u8 = null,
};
const JsonHit = struct {
    id: []const u8,
    kind: []const u8,
    title: []const u8,
    score: f32,
    exact: bool,
    matched_fields: []const []const u8,
    source: JsonSource,
    snippet: []const u8,
    aliases: []const []const u8,
};
const JsonSearch = struct {
    query: []const u8,
    class: []const u8,
    mode: []const u8,
    total: u32,
    hits: []JsonHit,
};
const JsonExplanation = struct {
    id: []const u8,
    kind: []const u8,
    title: []const u8,
    signature: ?[]const u8,
    summary: ?[]const u8,
    source: JsonSource,
    aliases: []const []const u8,
    members: []const []const u8,
    examples: []const []const u8,
    docs: []const []const u8,
    guidance: []const []const u8,
};
const JsonNeighbor = struct {
    id: []const u8,
    kind: []const u8,
    depth: u8,
    direction: []const u8,
    weight: f32,
    evidence: []const u8,
};
const JsonNeighbors = struct {
    id: []const u8,
    neighbors: []JsonNeighbor,
};
const JsonHop = struct {
    from: []const u8,
    to: []const u8,
    kind: []const u8,
};
const JsonPath = struct {
    from: []const u8,
    to: []const u8,
    found: bool,
    hops: []JsonHop,
};

const Rendered = struct {
    bytes: []const u8,
};

fn renderSearchHuman(allocator: std.mem.Allocator, engine: *const Engine, explain: bool, color: Color) !Rendered {
    var aw = std.Io.Writer.Allocating.init(allocator);
    errdefer aw.deinit();
    var response = try testResponse(allocator);
    defer freeTestResponse(&response);
    try writeHumanWith(&aw.writer, engine, &response, .{ .explain = explain, .color = color });
    return .{ .bytes = try aw.toOwnedSlice() };
}

test "search_render human output carries id kind score source and snippet" {
    const bytes = try encodeFixture(testing.allocator);
    defer testing.allocator.free(bytes);
    var engine = try engine_mod.init(testing.allocator, bytes);
    defer engine_mod.deinit(&engine);

    const rendered = try renderSearchHuman(testing.allocator, &engine, false, .never);
    defer testing.allocator.free(rendered.bytes);
    const text = rendered.bytes;

    try testing.expect(std.mem.indexOf(u8, text, "std.ArrayList") != null);
    try testing.expect(std.mem.indexOf(u8, text, "symbol") != null);
    try testing.expect(std.mem.indexOf(u8, text, "9.500") != null);
    try testing.expect(std.mem.indexOf(u8, text, "lib/std/array_list.zig:1") != null);
    try testing.expect(std.mem.indexOf(u8, text, "A contiguous growable array type.") != null);
    // Top relationships are rendered with their edge kind.
    try testing.expect(std.mem.indexOf(u8, text, "member_of") != null);
}

test "search_render explain appends score components and matched fields" {
    const bytes = try encodeFixture(testing.allocator);
    defer testing.allocator.free(bytes);
    var engine = try engine_mod.init(testing.allocator, bytes);
    defer engine_mod.deinit(&engine);

    const plain = try renderSearchHuman(testing.allocator, &engine, false, .never);
    defer testing.allocator.free(plain.bytes);
    const explained = try renderSearchHuman(testing.allocator, &engine, true, .never);
    defer testing.allocator.free(explained.bytes);

    try testing.expect(std.mem.indexOf(u8, explained.bytes, "explain:") != null);
    try testing.expect(std.mem.indexOf(u8, explained.bytes, "bm25") != null);
    try testing.expect(std.mem.indexOf(u8, explained.bytes, "routing") != null);
    try testing.expect(std.mem.indexOf(u8, explained.bytes, "coverage") != null);
    try testing.expect(std.mem.indexOf(u8, explained.bytes, "collapsed") != null);
    try testing.expect(std.mem.indexOf(u8, explained.bytes, "title") != null);
    try testing.expect(std.mem.indexOf(u8, explained.bytes, "summary") != null);
    try testing.expect(std.mem.indexOf(u8, explained.bytes, "exact") != null);
    try testing.expect(explained.bytes.len > plain.bytes.len);
}

test "search_render json exposes the frozen keys and parses" {
    const bytes = try encodeFixture(testing.allocator);
    defer testing.allocator.free(bytes);
    var engine = try engine_mod.init(testing.allocator, bytes);
    defer engine_mod.deinit(&engine);

    var aw = std.Io.Writer.Allocating.init(testing.allocator);
    defer aw.deinit();
    var response = try testResponse(testing.allocator);
    defer freeTestResponse(&response);
    try writeJsonWith(&aw.writer, &engine, &response, .{ .mode = .bm25 });

    var parsed = try std.json.parseFromSlice(JsonSearch, testing.allocator, aw.written(), .{ .allocate = .alloc_always });
    defer parsed.deinit();
    const value = parsed.value;

    try testing.expectEqualStrings("growable array", value.query);
    try testing.expectEqualStrings("natural_language", value.class);
    try testing.expectEqualStrings("bm25", value.mode);
    try testing.expectEqual(@as(u32, 1), value.total);
    try testing.expectEqual(@as(usize, 1), value.hits.len);

    const hit = value.hits[0];
    try testing.expectEqualStrings("std.ArrayList", hit.id);
    try testing.expectEqualStrings("symbol", hit.kind);
    try testing.expectEqualStrings("ArrayList", hit.title);
    try testing.expectApproxEqAbs(@as(f32, 9.5), hit.score, 0.001);
    try testing.expect(!hit.exact);
    try testing.expectEqual(@as(usize, 2), hit.matched_fields.len);
    try testing.expectEqualStrings("title", hit.matched_fields[0]);
    try testing.expectEqualStrings("summary", hit.matched_fields[1]);
    try testing.expectEqualStrings("lib/std/array_list.zig", hit.source.path.?);
    try testing.expectEqual(@as(?u32, 1), hit.source.line);
    try testing.expectEqual(@as(?[]const u8, null), hit.source.url);
    try testing.expectEqualStrings("A contiguous growable array type.", hit.snippet);
    try testing.expectEqual(@as(usize, 1), hit.aliases.len);
    try testing.expectEqualStrings("std.array_list.ArrayList", hit.aliases[0]);
}

test "search_render never colours under the default, NO_COLOR, or json" {
    const bytes = try encodeFixture(testing.allocator);
    defer testing.allocator.free(bytes);
    var engine = try engine_mod.init(testing.allocator, bytes);
    defer engine_mod.deinit(&engine);

    // The frozen `writeHuman` entry point is always plain.
    var plain = std.Io.Writer.Allocating.init(testing.allocator);
    defer plain.deinit();
    var response = try testResponse(testing.allocator);
    defer freeTestResponse(&response);
    try writeHuman(&plain.writer, &engine, &response, false);
    try testing.expect(std.mem.indexOfScalar(u8, plain.written(), 0x1b) == null);

    const defaulted = try renderSearchHuman(testing.allocator, &engine, true, .never);
    defer testing.allocator.free(defaulted.bytes);
    try testing.expect(std.mem.indexOfScalar(u8, defaulted.bytes, 0x1b) == null);

    var json_buffer = std.Io.Writer.Allocating.init(testing.allocator);
    defer json_buffer.deinit();
    try writeJson(&json_buffer.writer, &engine, &response);
    try testing.expect(std.mem.indexOfScalar(u8, json_buffer.written(), 0x1b) == null);

    // Colour is only ever produced when the caller explicitly asks for it.
    const coloured = try renderSearchHuman(testing.allocator, &engine, false, .always);
    defer testing.allocator.free(coloured.bytes);
    try testing.expect(std.mem.indexOfScalar(u8, coloured.bytes, 0x1b) != null);
}

test "search_render explanation views render human and frozen json" {
    const bytes = try encodeFixture(testing.allocator);
    defer testing.allocator.free(bytes);
    var engine = try engine_mod.init(testing.allocator, bytes);
    defer engine_mod.deinit(&engine);

    var e = try explore.explain(&engine.decoded, testing.allocator, 0);
    defer explore.deinitExplanation(&engine.decoded, testing.allocator, &e);

    var aw = std.Io.Writer.Allocating.init(testing.allocator);
    defer aw.deinit();
    try writeExplanationHuman(&aw.writer, &engine, &e, .never);
    const human = aw.written();
    try testing.expect(std.mem.indexOf(u8, human, "std.ArrayList") != null);
    try testing.expect(std.mem.indexOf(u8, human, "symbol") != null);
    try testing.expect(std.mem.indexOf(u8, human, "lib/std/array_list.zig:1") != null);
    try testing.expect(std.mem.indexOf(u8, human, "ArrayList") != null);
    try testing.expect(std.mem.indexOfScalar(u8, human, 0x1b) == null);

    aw.clearRetainingCapacity();
    try writeExplanationJson(&aw.writer, &engine, &e);
    var parsed = try std.json.parseFromSlice(JsonExplanation, testing.allocator, aw.written(), .{ .allocate = .alloc_always });
    defer parsed.deinit();
    try testing.expectEqualStrings("std.ArrayList", parsed.value.id);
    try testing.expectEqualStrings("symbol", parsed.value.kind);
    try testing.expectEqualStrings("ArrayList", parsed.value.title);
    try testing.expectEqualStrings("pub fn ArrayList(comptime T: type) type", parsed.value.signature.?);
    try testing.expectEqualStrings("lib/std/array_list.zig", parsed.value.source.path.?);
    try testing.expectEqual(@as(usize, 1), parsed.value.aliases.len);
    try testing.expectEqualStrings("std.array_list.ArrayList", parsed.value.aliases[0]);
}

test "search_render neighbors views render human and frozen json" {
    const bytes = try encodeFixture(testing.allocator);
    defer testing.allocator.free(bytes);
    var engine = try engine_mod.init(testing.allocator, bytes);
    defer engine_mod.deinit(&engine);

    const list = try explore.neighbors(&engine.decoded, testing.allocator, 0, 1, &.{}, 0);
    defer explore.deinitNeighbors(testing.allocator, list);
    try testing.expect(list.len > 0);

    var aw = std.Io.Writer.Allocating.init(testing.allocator);
    defer aw.deinit();
    try writeNeighborsHuman(&aw.writer, &engine, "std.ArrayList", list, .never);
    const human = aw.written();
    try testing.expect(std.mem.indexOf(u8, human, "std.ArrayList") != null);
    try testing.expect(std.mem.indexOf(u8, human, "lang:Optionals") != null);
    try testing.expect(std.mem.indexOf(u8, human, "member_of") != null);
    try testing.expect(std.mem.indexOfScalar(u8, human, 0x1b) == null);

    aw.clearRetainingCapacity();
    try writeNeighborsJson(&aw.writer, &engine, "std.ArrayList", list);
    var parsed = try std.json.parseFromSlice(JsonNeighbors, testing.allocator, aw.written(), .{ .allocate = .alloc_always });
    defer parsed.deinit();
    try testing.expectEqualStrings("std.ArrayList", parsed.value.id);
    try testing.expect(parsed.value.neighbors.len >= 2);
    var saw_out = false;
    var saw_in = false;
    for (parsed.value.neighbors) |neighbor| {
        if (std.mem.eql(u8, neighbor.direction, "outgoing")) saw_out = true;
        if (std.mem.eql(u8, neighbor.direction, "incoming")) saw_in = true;
        try testing.expect(!std.mem.eql(u8, neighbor.id, "std.ArrayList"));
    }
    try testing.expect(saw_out and saw_in);
}

test "search_render path views render human and frozen json" {
    const bytes = try encodeFixture(testing.allocator);
    defer testing.allocator.free(bytes);
    var engine = try engine_mod.init(testing.allocator, bytes);
    defer engine_mod.deinit(&engine);

    var p = (try explore.path(&engine.decoded, testing.allocator, 0, 1, 3)).?;
    defer explore.deinitPath(testing.allocator, &p);

    var aw = std.Io.Writer.Allocating.init(testing.allocator);
    defer aw.deinit();
    try writePathHuman(&aw.writer, &engine, "std.ArrayList", "lang:Optionals", &p, 3, .never);
    const human = aw.written();
    try testing.expect(std.mem.indexOf(u8, human, "std.ArrayList -> lang:Optionals") != null);
    try testing.expect(std.mem.indexOf(u8, human, "member_of") != null);
    try testing.expect(std.mem.indexOfScalar(u8, human, 0x1b) == null);

    aw.clearRetainingCapacity();
    try writePathJson(&aw.writer, &engine, "std.ArrayList", "lang:Optionals", &p);
    var parsed = try std.json.parseFromSlice(JsonPath, testing.allocator, aw.written(), .{ .allocate = .alloc_always });
    defer parsed.deinit();
    try testing.expectEqualStrings("std.ArrayList", parsed.value.from);
    try testing.expectEqualStrings("lang:Optionals", parsed.value.to);
    try testing.expect(parsed.value.found);
    try testing.expectEqual(@as(usize, 1), parsed.value.hops.len);
    try testing.expectEqualStrings("std.ArrayList", parsed.value.hops[0].from);
    try testing.expectEqualStrings("lang:Optionals", parsed.value.hops[0].to);
    try testing.expectEqualStrings("member_of", parsed.value.hops[0].kind);

    // The not-found shape stays parseable.
    aw.clearRetainingCapacity();
    try writePathJson(&aw.writer, &engine, "std.ArrayList", "std.Nope", null);
    var missing = try std.json.parseFromSlice(JsonPath, testing.allocator, aw.written(), .{ .allocate = .alloc_always });
    defer missing.deinit();
    try testing.expect(!missing.value.found);
    try testing.expectEqual(@as(usize, 0), missing.value.hops.len);
}
