//! Phase 2 search module: `explain`, `neighbors`, `path`, and `examplesFor`.
//!
//! Every view is a pure read over a decoded `ZHG1` artifact: no CLI parsing,
//! no file I/O, no corpus access. The graph carries no CSR adjacency (only the
//! serializer emits one), so `neighbors`/`path` build a one-shot adjacency
//! index per call with a counting sort: `O(N + E)` time and memory, after
//! which every BFS expansion is `O(1)` per adjacent edge.
//!
//! ## Determinism
//!
//! - Frontier nodes are expanded in ascending node index.
//! - Per node, outgoing edges are expanded before incoming ones; within each
//!   direction edges are ordered by `(kind tag, other node index, edge index)`.
//! - `neighbors` returns at most one entry per node (the first edge seen, which
//!   is the shallowest and, at equal depth, the lowest kind tag), ordered by
//!   `(depth, kind tag, node index, outgoing before incoming)`.
//! - `explain`/`examplesFor` lists are deduplicated and sorted by node index.
//! - `path` is a shortest path over the same deterministic BFS order.
//!
//! Node indices are the deterministic `u32` ids handed out by `Graph.addNode`.
//! `limit == 0` means "unlimited" for `neighbors` and `examplesFor`.
//!
//! ## `Explanation.aliases`
//!
//! Alias *strings* live on the node itself (`graph.Node.aliases`). The frozen
//! contract exposes `aliases` as node indices, so it collects the nodes
//! connected by `alternative_to` edges in either direction, plus any node that
//! one of this node's alias strings resolves to (never the node itself). The
//! current artifact has no `alternative_to` edges, so the list is empty there;
//! the CLI should serialize `node.aliases` for the human/JSON alias strings.

const std = @import("std");
const zhg = @import("zhg");
const graph = zhg.graph;

pub const Neighbor = struct {
    node: u32,
    kind: graph.EdgeKind,
    depth: u8,
    outgoing: bool,
    weight: f32,
    evidence: []const u8, // owned
};

pub const Path = struct {
    nodes: []u32, // owned
    kinds: []graph.EdgeKind, // owned; len == nodes.len - 1
};

pub const Explanation = struct {
    node: u32,
    id: []const u8, // borrowed from graph
    signature: ?[]const u8, // borrowed from graph
    aliases: []const u32, // owned
    members: []u32, // owned
    examples: []u32, // owned
    docs: []u32, // owned
    guidance: []u32, // owned
};

/// One edge selected while expanding a node, with the endpoint on the far
/// side and which direction supplied it.
const EdgeRef = struct {
    edge: u32,
    other: u32,
    outgoing: bool,
};

/// One-shot bidirectional adjacency: edge indices grouped by source and by
/// destination with counting sort, so BFS never rescans the edge array.
const Adjacency = struct {
    edges: []const graph.Edge,
    out_offsets: []u32,
    out_edges: []u32,
    in_offsets: []u32,
    in_edges: []u32,

    fn init(allocator: std.mem.Allocator, g: *const graph.Graph) !Adjacency {
        const node_count = g.nodes.items.len;
        const edge_count = g.edges.items.len;
        const out_offsets = try allocator.alloc(u32, node_count + 1);
        errdefer allocator.free(out_offsets);
        const in_offsets = try allocator.alloc(u32, node_count + 1);
        errdefer allocator.free(in_offsets);
        const out_edges = try allocator.alloc(u32, edge_count);
        errdefer allocator.free(out_edges);
        const in_edges = try allocator.alloc(u32, edge_count);
        errdefer allocator.free(in_edges);

        @memset(out_offsets, 0);
        @memset(in_offsets, 0);
        for (g.edges.items) |edge| {
            out_offsets[edge.src + 1] += 1;
            in_offsets[edge.dst + 1] += 1;
        }
        for (1..node_count + 1) |i| {
            out_offsets[i] += out_offsets[i - 1];
            in_offsets[i] += in_offsets[i - 1];
        }

        const out_cursor = try allocator.alloc(u32, node_count);
        defer allocator.free(out_cursor);
        const in_cursor = try allocator.alloc(u32, node_count);
        defer allocator.free(in_cursor);
        @memcpy(out_cursor, out_offsets[0..node_count]);
        @memcpy(in_cursor, in_offsets[0..node_count]);
        for (g.edges.items, 0..) |edge, i| {
            out_edges[out_cursor[edge.src]] = @intCast(i);
            out_cursor[edge.src] += 1;
            in_edges[in_cursor[edge.dst]] = @intCast(i);
            in_cursor[edge.dst] += 1;
        }

        return .{
            .edges = g.edges.items,
            .out_offsets = out_offsets,
            .out_edges = out_edges,
            .in_offsets = in_offsets,
            .in_edges = in_edges,
        };
    }

    fn deinit(self: *Adjacency, allocator: std.mem.Allocator) void {
        allocator.free(self.out_offsets);
        allocator.free(self.out_edges);
        allocator.free(self.in_offsets);
        allocator.free(self.in_edges);
        self.* = undefined;
    }

    /// Appends every edge adjacent to `node`, outgoing first, that passes the
    /// kind filter. Caller sorts with `edgeRefLessThan` for deterministic order.
    fn collect(
        self: *const Adjacency,
        allocator: std.mem.Allocator,
        node: u32,
        kinds: []const graph.EdgeKind,
        out: *std.ArrayList(EdgeRef),
    ) !void {
        const node_count: usize = self.out_offsets.len - 1;
        if (node >= node_count) return error.InvalidNode;
        for (self.out_edges[self.out_offsets[node]..self.out_offsets[node + 1]]) |edge_idx| {
            const edge = self.edges[edge_idx];
            if (!kindAllowed(edge.kind, kinds)) continue;
            try out.append(allocator, .{ .edge = edge_idx, .other = edge.dst, .outgoing = true });
        }
        for (self.in_edges[self.in_offsets[node]..self.in_offsets[node + 1]]) |edge_idx| {
            const edge = self.edges[edge_idx];
            if (!kindAllowed(edge.kind, kinds)) continue;
            try out.append(allocator, .{ .edge = edge_idx, .other = edge.src, .outgoing = false });
        }
    }
};

fn kindAllowed(kind: graph.EdgeKind, kinds: []const graph.EdgeKind) bool {
    if (kinds.len == 0) return true;
    for (kinds) |candidate| {
        if (candidate == kind) return true;
    }
    return false;
}

fn edgeRefLessThan(edges: []const graph.Edge, a: EdgeRef, b: EdgeRef) bool {
    const ka = @backingInt(edges[a.edge].kind);
    const kb = @backingInt(edges[b.edge].kind);
    if (ka != kb) return ka < kb;
    if (a.other != b.other) return a.other < b.other;
    if (a.outgoing != b.outgoing) return a.outgoing;
    return a.edge < b.edge;
}

fn neighborLessThan(_: void, a: Neighbor, b: Neighbor) bool {
    if (a.depth != b.depth) return a.depth < b.depth;
    const ka = @backingInt(a.kind);
    const kb = @backingInt(b.kind);
    if (ka != kb) return ka < kb;
    if (a.node != b.node) return a.node < b.node;
    if (a.outgoing != b.outgoing) return a.outgoing;
    return false;
}

fn freeNeighbors(allocator: std.mem.Allocator, list: []Neighbor) void {
    for (list) |neighbor| allocator.free(neighbor.evidence);
    allocator.free(list);
}

/// Adds `value` to a sorted-by-index list unless it is already present.
/// Lists are small (bounded by node degree), so a linear check is fine and
/// keeps the builder allocation-free beyond the list itself.
fn appendUnique(list: *std.ArrayList(u32), allocator: std.mem.Allocator, value: u32) !void {
    for (list.items) |existing| {
        if (existing == value) return;
    }
    try list.append(allocator, value);
}

/// Node identity plus the edge-derived index lists. `id`/`signature` are
/// borrowed from the graph; every list is owned by `allocator` and released by
/// `deinitExplanation`.
pub fn explain(decoded: *const zhg.Decoded, allocator: std.mem.Allocator, node: u32) !Explanation {
    const g = &decoded.graph;
    if (node >= g.nodes.items.len) return error.InvalidNode;
    const n = g.nodes.items[node];

    var aliases = std.ArrayList(u32).empty;
    errdefer aliases.deinit(allocator);
    var members = std.ArrayList(u32).empty;
    errdefer members.deinit(allocator);
    var examples = std.ArrayList(u32).empty;
    errdefer examples.deinit(allocator);
    var docs = std.ArrayList(u32).empty;
    errdefer docs.deinit(allocator);
    var guidance = std.ArrayList(u32).empty;
    errdefer guidance.deinit(allocator);

    // Alias strings are node-local; only an alias that names another node can
    // contribute an index here (an alias always resolves to `node` itself).
    for (n.aliases) |alias| {
        if (g.byId(alias)) |idx| {
            if (idx != node) try appendUnique(&aliases, allocator, idx);
        }
    }

    for (g.edges.items) |edge| {
        switch (edge.kind) {
            .contains => {
                if (edge.src == node) try appendUnique(&members, allocator, edge.dst);
            },
            .member_of => {
                if (edge.dst == node) try appendUnique(&members, allocator, edge.src);
            },
            .documents => {
                if (edge.src == node) try appendUnique(&docs, allocator, edge.dst);
                if (edge.dst == node) try appendUnique(&docs, allocator, edge.src);
            },
            .example_of => {
                if (edge.dst == node) try appendUnique(&examples, allocator, edge.src);
            },
            .guidance_for => {
                if (edge.dst == node) try appendUnique(&guidance, allocator, edge.src);
                if (edge.src == node) try appendUnique(&guidance, allocator, edge.dst);
            },
            .alternative_to => {
                if (edge.src == node) try appendUnique(&aliases, allocator, edge.dst);
                if (edge.dst == node) try appendUnique(&aliases, allocator, edge.src);
            },
            else => {},
        }
    }

    std.mem.sort(u32, aliases.items, {}, std.sort.asc(u32));
    std.mem.sort(u32, members.items, {}, std.sort.asc(u32));
    std.mem.sort(u32, examples.items, {}, std.sort.asc(u32));
    std.mem.sort(u32, docs.items, {}, std.sort.asc(u32));
    std.mem.sort(u32, guidance.items, {}, std.sort.asc(u32));

    // Ownership moves list by list; each errdefer keeps a later allocation
    // failure from leaking the slices already transferred.
    const aliases_owned = try aliases.toOwnedSlice(allocator);
    errdefer allocator.free(aliases_owned);
    const members_owned = try members.toOwnedSlice(allocator);
    errdefer allocator.free(members_owned);
    const examples_owned = try examples.toOwnedSlice(allocator);
    errdefer allocator.free(examples_owned);
    const docs_owned = try docs.toOwnedSlice(allocator);
    errdefer allocator.free(docs_owned);
    const guidance_owned = try guidance.toOwnedSlice(allocator);
    errdefer allocator.free(guidance_owned);

    return .{
        .node = node,
        .id = n.id,
        .signature = n.signature_text,
        .aliases = aliases_owned,
        .members = members_owned,
        .examples = examples_owned,
        .docs = docs_owned,
        .guidance = guidance_owned,
    };
}

pub fn deinitExplanation(decoded: *const zhg.Decoded, allocator: std.mem.Allocator, e: *Explanation) void {
    _ = decoded;
    allocator.free(e.aliases);
    allocator.free(e.members);
    allocator.free(e.examples);
    allocator.free(e.docs);
    allocator.free(e.guidance);
    e.* = undefined;
}

/// Breadth-first neighborhood in both edge directions out to `depth` hops
/// (depth 1 = direct neighbours). One entry per node; see the module docs for
/// the deterministic ordering. `kinds` empty means all kinds; `limit == 0`
/// means unlimited.
pub fn neighbors(
    decoded: *const zhg.Decoded,
    allocator: std.mem.Allocator,
    node: u32,
    depth: u8,
    kinds: []const graph.EdgeKind,
    limit: u32,
) ![]Neighbor {
    const g = &decoded.graph;
    if (node >= g.nodes.items.len) return error.InvalidNode;

    var result = std.ArrayList(Neighbor).empty;
    errdefer {
        for (result.items) |neighbor| allocator.free(neighbor.evidence);
        result.deinit(allocator);
    }

    var adjacency = try Adjacency.init(allocator, g);
    defer adjacency.deinit(allocator);

    const visited = try allocator.alloc(bool, g.nodes.items.len);
    defer allocator.free(visited);
    @memset(visited, false);
    visited[node] = true;

    var frontier = std.ArrayList(u32).empty;
    defer frontier.deinit(allocator);
    try frontier.append(allocator, node);

    var level: u8 = 1;
    while (level <= depth) : (level += 1) {
        if (frontier.items.len == 0) break;
        var next = std.ArrayList(u32).empty;
        errdefer next.deinit(allocator);
        var refs = std.ArrayList(EdgeRef).empty;
        defer refs.deinit(allocator);

        std.mem.sort(u32, frontier.items, {}, std.sort.asc(u32));
        for (frontier.items) |current| {
            refs.clearRetainingCapacity();
            try adjacency.collect(allocator, current, kinds, &refs);
            std.mem.sort(EdgeRef, refs.items, g.edges.items, edgeRefLessThan);
            for (refs.items) |ref| {
                if (visited[ref.other]) continue;
                visited[ref.other] = true;
                try next.append(allocator, ref.other);
                const edge = g.edges.items[ref.edge];
                // The evidence copy is not in `result` until `append` returns,
                // so a failed append must release it here: the outer errdefer
                // only knows about neighbours that already made it in.
                const evidence = try allocator.dupe(u8, edge.evidence);
                errdefer allocator.free(evidence);
                try result.append(allocator, .{
                    .node = ref.other,
                    .kind = edge.kind,
                    .depth = level,
                    .outgoing = ref.outgoing,
                    .weight = edge.weight,
                    .evidence = evidence,
                });
            }
        }

        frontier.deinit(allocator);
        frontier = next;
    }
    std.mem.sort(Neighbor, result.items, {}, neighborLessThan);
    if (limit != 0 and result.items.len > limit) {
        for (result.items[limit..]) |extra| allocator.free(extra.evidence);
        result.shrinkRetainingCapacity(@intCast(limit));
    }
    return try result.toOwnedSlice(allocator);
}

pub fn deinitNeighbors(allocator: std.mem.Allocator, list: []Neighbor) void {
    freeNeighbors(allocator, list);
}

/// Shortest-path BFS over both edge directions. Returns the node indices and
/// the edge kind of each hop (len(nodes) == len(kinds) + 1), or null when `to`
/// is not reachable within `max_depth` hops (0 hops = same node only).
pub fn path(
    decoded: *const zhg.Decoded,
    allocator: std.mem.Allocator,
    from: u32,
    to: u32,
    max_depth: u8,
) !?Path {
    const g = &decoded.graph;
    const node_count = g.nodes.items.len;
    if (from >= node_count or to >= node_count) return error.InvalidNode;

    if (from == to) {
        const nodes = try allocator.alloc(u32, 1);
        errdefer allocator.free(nodes);
        nodes[0] = from;
        return Path{ .nodes = nodes, .kinds = try allocator.alloc(graph.EdgeKind, 0) };
    }

    var adjacency = try Adjacency.init(allocator, g);
    defer adjacency.deinit(allocator);

    var visited = try allocator.alloc(bool, node_count);
    defer allocator.free(visited);
    @memset(visited, false);
    visited[from] = true;

    var parent = try allocator.alloc(u32, node_count);
    defer allocator.free(parent);
    @memset(parent, std.math.maxInt(u32));
    var parent_kind = try allocator.alloc(graph.EdgeKind, node_count);
    defer allocator.free(parent_kind);

    var frontier = std.ArrayList(u32).empty;
    defer frontier.deinit(allocator);
    try frontier.append(allocator, from);

    var found = false;
    var depth: u8 = 0;
    while (depth < max_depth and !found) : (depth += 1) {
        if (frontier.items.len == 0) break;
        var next = std.ArrayList(u32).empty;
        errdefer next.deinit(allocator);
        var refs = std.ArrayList(EdgeRef).empty;
        defer refs.deinit(allocator);

        std.mem.sort(u32, frontier.items, {}, std.sort.asc(u32));
        for (frontier.items) |current| {
            refs.clearRetainingCapacity();
            try adjacency.collect(allocator, current, &.{}, &refs);
            std.mem.sort(EdgeRef, refs.items, g.edges.items, edgeRefLessThan);
            for (refs.items) |ref| {
                if (visited[ref.other]) continue;
                visited[ref.other] = true;
                parent[ref.other] = current;
                parent_kind[ref.other] = g.edges.items[ref.edge].kind;
                try next.append(allocator, ref.other);
                if (ref.other == to) {
                    found = true;
                    break;
                }
            }
            if (found) break;
        }

        frontier.deinit(allocator);
        frontier = next;
    }

    if (!found) return null;

    // Reconstruct from `to` back to `from`, then reverse.
    var reversed_nodes = std.ArrayList(u32).empty;
    defer reversed_nodes.deinit(allocator);
    var reversed_kinds = std.ArrayList(graph.EdgeKind).empty;
    defer reversed_kinds.deinit(allocator);
    var cursor = to;
    try reversed_nodes.append(allocator, cursor);
    while (cursor != from) {
        const hop = parent[cursor];
        if (hop == std.math.maxInt(u32)) return null;
        try reversed_kinds.append(allocator, parent_kind[cursor]);
        cursor = hop;
        try reversed_nodes.append(allocator, cursor);
    }

    const nodes = try allocator.alloc(u32, reversed_nodes.items.len);
    errdefer allocator.free(nodes);
    for (reversed_nodes.items, 0..) |value, i| {
        nodes[nodes.len - 1 - i] = value;
    }
    const kinds = try allocator.alloc(graph.EdgeKind, reversed_kinds.items.len);
    errdefer allocator.free(kinds);
    for (reversed_kinds.items, 0..) |value, i| {
        kinds[kinds.len - 1 - i] = value;
    }
    return Path{ .nodes = nodes, .kinds = kinds };
}

pub fn deinitPath(allocator: std.mem.Allocator, p: *Path) void {
    allocator.free(p.nodes);
    allocator.free(p.kinds);
    p.* = undefined;
}

/// Example nodes owned by `owner` through `example_of` edges, ascending by node
/// index, capped at `limit` (0 = unlimited).
pub fn examplesFor(
    decoded: *const zhg.Decoded,
    allocator: std.mem.Allocator,
    owner: u32,
    limit: u32,
) ![]u32 {
    const g = &decoded.graph;
    if (owner >= g.nodes.items.len) return error.InvalidNode;

    var examples = std.ArrayList(u32).empty;
    errdefer examples.deinit(allocator);
    for (g.edges.items) |edge| {
        if (edge.kind != .example_of) continue;
        if (edge.dst != owner) continue;
        try appendUnique(&examples, allocator, edge.src);
    }
    std.mem.sort(u32, examples.items, {}, std.sort.asc(u32));
    if (limit != 0 and examples.items.len > limit) {
        examples.shrinkRetainingCapacity(@intCast(limit));
    }
    return try examples.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Fixture A: small in-code graph.
// ---------------------------------------------------------------------------

const testing = std.testing;

const Fixture = struct {
    allocator: std.mem.Allocator,
    graph: graph.Graph,

    fn init(allocator: std.mem.Allocator) !Fixture {
        var self = Fixture{ .allocator = allocator, .graph = graph.Graph.init(allocator) };
        errdefer self.graph.deinit();

        // 0 root, 1 child, 2/3 examples, 4 doc section, 5 guidance,
        // 6 alternative name, 7 leaf.
        _ = try self.graph.addNode(.{
            .id = "sym:root",
            .kind = .symbol,
            .title = "root",
            .summary = "root summary",
            .signature_text = "fn root() void",
            .source_path = "root.zig",
        });
        _ = try self.graph.addNode(.{
            .id = "sym:child",
            .kind = .symbol,
            .title = "child",
            .signature_text = "fn child() void",
            .source_path = "child.zig",
        });
        _ = try self.graph.addNode(.{ .id = "ex:a", .kind = .example, .title = "example a", .source_path = "ex_a.zig" });
        _ = try self.graph.addNode(.{ .id = "ex:b", .kind = .example, .title = "example b", .source_path = "ex_b.zig" });
        _ = try self.graph.addNode(.{ .id = "doc:section", .kind = .section, .title = "section", .source_path = "doc.html" });
        _ = try self.graph.addNode(.{ .id = "guide:g", .kind = .guidance, .title = "guidance", .source_path = "guide.html" });
        _ = try self.graph.addNode(.{ .id = "alt:other", .kind = .symbol, .title = "other", .source_path = "other.zig" });
        _ = try self.graph.addNode(.{ .id = "sym:leaf", .kind = .symbol, .title = "leaf", .source_path = "leaf.zig" });

        // root -> child via two kinds so first-wins dedupe is exercised.
        try self.graph.addEdge(0, 1, .contains, 1.0, "hierarchy");
        try self.graph.addEdge(0, 1, .calls, 1.0, "call site");
        try self.graph.addEdge(1, 0, .member_of, 1.0, "membership");
        try self.graph.addEdge(0, 4, .documents, 1.0, "documents");
        try self.graph.addEdge(4, 1, .documents, 1.0, "documents child");
        try self.graph.addEdge(2, 0, .example_of, 1.0, "example a");
        try self.graph.addEdge(3, 0, .example_of, 1.0, "example b");
        try self.graph.addEdge(5, 0, .guidance_for, 1.0, "guidance in");
        try self.graph.addEdge(0, 5, .guidance_for, 1.0, "guidance out");
        try self.graph.addEdge(0, 6, .alternative_to, 1.0, "alias out");
        try self.graph.addEdge(6, 0, .alternative_to, 1.0, "alias in");
        try self.graph.addEdge(1, 7, .contains, 1.0, "leaf");
        try self.graph.addEdge(7, 4, .references, 1.0, "see doc");
        return self;
    }

    fn deinit(self: *Fixture) void {
        self.graph.deinit();
        self.* = undefined;
    }

    fn decoded(self: *Fixture) zhg.Decoded {
        return .{
            .allocator = self.allocator,
            .graph = self.graph,
            .index = .{
                .terms = &.{},
                .doc_lengths = &.{},
                .field_lengths = &.{},
                .doc_count = 0,
                .avg_length = 0,
            },
            .productions = &.{},
            .stats = .{ .nodes = 0, .edges = 0, .declarations = 0, .examples = 0, .exclusions = 0, .unresolved = 0 },
            .manifest = .{
                .version = "",
                .files = &.{},
                .counts = .{
                    .headings = 0,
                    .pre_blocks = 0,
                    .grammar_rules = 0,
                    .std_files = 0,
                    .std_bytes = 0,
                    .ast_candidates = 0,
                    .ast_roots = 0,
                    .ast_by_kind = &.{},
                },
            },
        };
    }
};

fn expectSortedUnique(list: []const u32) !void {
    for (list, 0..) |value, i| {
        if (i == 0) continue;
        try testing.expect(list[i - 1] < value);
    }
}

test "search_explore explain lists derive from edges and dedupe" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    var decoded = fixture.decoded();

    var e = try explain(&decoded, testing.allocator, 0);
    defer deinitExplanation(&decoded, testing.allocator, &e);

    try testing.expectEqual(@as(u32, 0), e.node);
    try testing.expectEqualStrings("sym:root", e.id);
    try testing.expectEqualStrings("fn root() void", e.signature.?);
    try testing.expectEqualSlices(u32, &.{6}, e.aliases);
    try testing.expectEqualSlices(u32, &.{1}, e.members);
    try testing.expectEqualSlices(u32, &.{ 2, 3 }, e.examples);
    try testing.expectEqualSlices(u32, &.{4}, e.docs);
    try testing.expectEqualSlices(u32, &.{5}, e.guidance);

    var child = try explain(&decoded, testing.allocator, 1);
    defer deinitExplanation(&decoded, testing.allocator, &child);
    // `documents` in both directions: the parent section and the leaf's ref.
    try testing.expectEqualSlices(u32, &.{4}, child.docs);
    try testing.expectEqualSlices(u32, &.{}, child.aliases);
    try testing.expectEqualSlices(u32, &.{}, child.examples);
    try testing.expectEqualSlices(u32, &.{}, child.guidance);
}

test "search_explore explain returns a borrow and owned lists for every node" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    var decoded = fixture.decoded();

    for (0..fixture.graph.nodes.items.len) |idx| {
        var e = try explain(&decoded, testing.allocator, @intCast(idx));
        defer deinitExplanation(&decoded, testing.allocator, &e);
        try testing.expectEqualStrings(fixture.graph.nodes.items[idx].id, e.id);
        try expectSortedUnique(e.aliases);
        try expectSortedUnique(e.members);
        try expectSortedUnique(e.examples);
        try expectSortedUnique(e.docs);
        try expectSortedUnique(e.guidance);
    }
    try testing.expectError(error.InvalidNode, explain(&decoded, testing.allocator, 99));
}

test "search_explore neighbors is bidirectional, deduped and ordered" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    var decoded = fixture.decoded();

    const depth1 = try neighbors(&decoded, testing.allocator, 0, 1, &.{}, 0);
    defer deinitNeighbors(testing.allocator, depth1);
    // Ordered by (depth, kind tag, node index): contains, documents,
    // example_of, alternative_to, guidance_for.
    try testing.expectEqual(@as(usize, 6), depth1.len);
    const expected_nodes = [_]u32{ 1, 4, 2, 3, 6, 5 };
    for (depth1, expected_nodes) |actual, expected| {
        try testing.expectEqual(expected, actual.node);
        try testing.expectEqual(@as(u8, 1), actual.depth);
    }
    try testing.expectEqual(graph.EdgeKind.contains, depth1[0].kind);
    try testing.expect(depth1[0].outgoing);
    try testing.expectEqualStrings("hierarchy", depth1[0].evidence);
    try testing.expectEqual(graph.EdgeKind.documents, depth1[1].kind);
    try testing.expect(depth1[1].outgoing);
    try testing.expectEqual(graph.EdgeKind.example_of, depth1[2].kind);
    try testing.expect(!depth1[2].outgoing);
    try testing.expectEqual(graph.EdgeKind.alternative_to, depth1[4].kind);
    try testing.expectEqual(graph.EdgeKind.guidance_for, depth1[5].kind);

    const depth2 = try neighbors(&decoded, testing.allocator, 0, 2, &.{}, 0);
    defer deinitNeighbors(testing.allocator, depth2);
    try testing.expectEqual(@as(usize, 7), depth2.len);
    try testing.expectEqual(@as(u32, 7), depth2[6].node);
    try testing.expectEqual(@as(u8, 2), depth2[6].depth);

    const filtered = try neighbors(&decoded, testing.allocator, 0, 1, &.{.example_of}, 0);
    defer deinitNeighbors(testing.allocator, filtered);
    try testing.expectEqual(@as(usize, 2), filtered.len);
    try testing.expectEqual(@as(u32, 2), filtered[0].node);
    try testing.expectEqual(@as(u32, 3), filtered[1].node);

    const limited = try neighbors(&decoded, testing.allocator, 0, 1, &.{}, 2);
    defer deinitNeighbors(testing.allocator, limited);
    try testing.expectEqual(@as(usize, 2), limited.len);
    try testing.expectEqual(@as(u32, 4), limited[1].node);

    const zero = try neighbors(&decoded, testing.allocator, 0, 0, &.{}, 0);
    defer deinitNeighbors(testing.allocator, zero);
    try testing.expectEqual(@as(usize, 0), zero.len);

    try testing.expectError(error.InvalidNode, neighbors(&decoded, testing.allocator, 99, 1, &.{}, 0));
}

test "search_explore neighbors and path are deterministic" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    var decoded = fixture.decoded();

    const first = try neighbors(&decoded, testing.allocator, 0, 2, &.{}, 0);
    defer deinitNeighbors(testing.allocator, first);
    const second = try neighbors(&decoded, testing.allocator, 0, 2, &.{}, 0);
    defer deinitNeighbors(testing.allocator, second);
    try testing.expectEqual(first.len, second.len);
    for (first, second) |a, b| {
        try testing.expectEqual(a.node, b.node);
        try testing.expectEqual(a.kind, b.kind);
        try testing.expectEqual(a.depth, b.depth);
        try testing.expectEqual(a.outgoing, b.outgoing);
        try testing.expectEqualStrings(a.evidence, b.evidence);
    }

    var p1 = (try path(&decoded, testing.allocator, 0, 7, 2)) orelse return error.TestUnexpectedResult;
    defer deinitPath(testing.allocator, &p1);
    var p2 = (try path(&decoded, testing.allocator, 0, 7, 2)) orelse return error.TestUnexpectedResult;
    defer deinitPath(testing.allocator, &p2);
    try testing.expectEqualSlices(u32, p1.nodes, p2.nodes);
    try testing.expectEqualSlices(graph.EdgeKind, p1.kinds, p2.kinds);
}

test "search_explore path finds 1-hop and 2-hop paths and caps depth" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    var decoded = fixture.decoded();

    var one = (try path(&decoded, testing.allocator, 0, 4, 3)) orelse return error.TestUnexpectedResult;
    defer deinitPath(testing.allocator, &one);
    try testing.expectEqualSlices(u32, &.{ 0, 4 }, one.nodes);
    try testing.expectEqualSlices(graph.EdgeKind, &.{.documents}, one.kinds);

    var two = (try path(&decoded, testing.allocator, 0, 7, 2)) orelse return error.TestUnexpectedResult;
    defer deinitPath(testing.allocator, &two);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 7 }, two.nodes);
    try testing.expectEqualSlices(graph.EdgeKind, &.{ .contains, .contains }, two.kinds);

    // Beyond max-depth: null, not an error.
    try testing.expect((try path(&decoded, testing.allocator, 0, 7, 1)) == null);
    try testing.expect((try path(&decoded, testing.allocator, 0, 7, 0)) == null);
    try testing.expectError(error.InvalidNode, path(&decoded, testing.allocator, 0, 99, 2));

    var same = (try path(&decoded, testing.allocator, 3, 3, 0)) orelse return error.TestUnexpectedResult;
    defer deinitPath(testing.allocator, &same);
    try testing.expectEqualSlices(u32, &.{3}, same.nodes);
    try testing.expectEqual(@as(usize, 0), same.kinds.len);
}

test "search_explore examplesFor returns sorted owned example nodes" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    var decoded = fixture.decoded();

    const all = try examplesFor(&decoded, testing.allocator, 0, 0);
    defer testing.allocator.free(all);
    try testing.expectEqualSlices(u32, &.{ 2, 3 }, all);

    const one = try examplesFor(&decoded, testing.allocator, 0, 1);
    defer testing.allocator.free(one);
    try testing.expectEqualSlices(u32, &.{2}, one);

    const none = try examplesFor(&decoded, testing.allocator, 1, 0);
    defer testing.allocator.free(none);
    try testing.expectEqual(@as(usize, 0), none.len);

    try testing.expectError(error.InvalidNode, examplesFor(&decoded, testing.allocator, 99, 0));
}

// --- OOM-path regression: every induced allocation failure must free
// everything already allocated (no partial results, no leaked evidence). ---

fn explainOomProbe(allocator: std.mem.Allocator, fixture: *Fixture) !void {
    var decoded = fixture.decoded();
    var explanation = try explain(&decoded, allocator, 0);
    deinitExplanation(&decoded, allocator, &explanation);
}

fn neighborsOomProbe(allocator: std.mem.Allocator, fixture: *Fixture) !void {
    var decoded = fixture.decoded();
    const list = try neighbors(&decoded, allocator, 0, 2, &.{}, 0);
    deinitNeighbors(allocator, list);
}

fn pathOomProbe(allocator: std.mem.Allocator, fixture: *Fixture) !void {
    var decoded = fixture.decoded();
    var found = (try path(&decoded, allocator, 0, 7, 2)) orelse return error.TestUnexpectedResult;
    deinitPath(allocator, &found);
}

fn examplesOomProbe(allocator: std.mem.Allocator, fixture: *Fixture) !void {
    var decoded = fixture.decoded();
    const examples = try examplesFor(&decoded, allocator, 0, 0);
    allocator.free(examples);
}

test "search_explore views free every allocation when an allocation fails" {
    var fixture = try Fixture.init(testing.allocator);
    defer fixture.deinit();
    try testing.checkAllAllocationFailures(testing.allocator, explainOomProbe, .{&fixture});
    try testing.checkAllAllocationFailures(testing.allocator, neighborsOomProbe, .{&fixture});
    try testing.checkAllAllocationFailures(testing.allocator, pathOomProbe, .{&fixture});
    try testing.checkAllAllocationFailures(testing.allocator, examplesOomProbe, .{&fixture});
}

// ---------------------------------------------------------------------------
// Fixture B: the real artifact, read-only.
// ---------------------------------------------------------------------------

fn decodeArtifact(decoded: *zhg.Decoded) !bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, ".zig-cache/knowledge.zhg", testing.allocator, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer testing.allocator.free(bytes);
    decoded.* = try zhg.decode(testing.allocator, bytes);
    return true;
}

fn expectNeighborOrder(list: []const Neighbor) !void {
    for (list, 0..) |neighbor, i| {
        if (i == 0) continue;
        const previous = list[i - 1];
        const in_order = previous.depth < neighbor.depth or
            (previous.depth == neighbor.depth and
                (@backingInt(previous.kind) < @backingInt(neighbor.kind) or
                    (@backingInt(previous.kind) == @backingInt(neighbor.kind) and
                        (previous.node < neighbor.node or
                            (previous.node == neighbor.node and !previous.outgoing and neighbor.outgoing)))));
        try testing.expect(in_order);
        try testing.expect(previous.node != neighbor.node);
    }
}

test "search_explore real artifact explain neighbors and path" {
    var decoded: zhg.Decoded = undefined;
    if (!try decodeArtifact(&decoded)) return error.SkipZigTest;
    defer decoded.deinit();
    const g = &decoded.graph;

    // --- explain lang:Optionals ---
    const optionals = g.byId("lang:Optionals") orelse return error.TestUnexpectedResult;
    const node = g.nodes.items[optionals];
    try testing.expectEqualStrings("langref.html", node.source_path.?);

    var explanation = try explain(&decoded, testing.allocator, optionals);
    defer deinitExplanation(&decoded, testing.allocator, &explanation);
    try testing.expectEqualStrings("lang:Optionals", explanation.id);
    try testing.expectEqual(optionals, explanation.node);
    // Source: borrowed from the graph node (checked above); the signature is
    // null for sections.
    try testing.expect(explanation.signature == null);
    // No alternative_to edges exist in this artifact, so index aliases are
    // empty; the alias strings themselves are checked below on std.ArrayList.
    try testing.expectEqual(@as(usize, 0), explanation.aliases.len);
    try testing.expectEqual(@as(usize, 3), explanation.members.len);
    try testing.expectEqual(@as(usize, 5), explanation.examples.len);
    try testing.expectEqual(@as(usize, 5), explanation.docs.len);
    try testing.expectEqual(@as(usize, 3), explanation.guidance.len);
    try expectSortedUnique(explanation.members);
    try expectSortedUnique(explanation.examples);
    try expectSortedUnique(explanation.docs);
    try expectSortedUnique(explanation.guidance);

    // --- explain std.ArrayList aliases ---
    const array_list = g.byId("std.ArrayList") orelse return error.TestUnexpectedResult;
    const al_node = g.nodes.items[array_list];
    var has_alias = false;
    for (al_node.aliases) |alias| {
        if (std.mem.eql(u8, alias, "std.ArrayListUnmanaged")) has_alias = true;
    }
    try testing.expect(has_alias);

    // --- neighbors std.ArrayList ---
    const direct = try neighbors(&decoded, testing.allocator, array_list, 1, &.{}, 0);
    defer deinitNeighbors(testing.allocator, direct);
    try testing.expect(direct.len != 0);
    try expectNeighborOrder(direct);
    for (direct) |neighbor| try testing.expectEqual(@as(u8, 1), neighbor.depth);

    const calls_only = try neighbors(&decoded, testing.allocator, array_list, 1, &.{.calls}, 0);
    defer deinitNeighbors(testing.allocator, calls_only);
    try testing.expect(calls_only.len != 0);
    for (calls_only) |neighbor| try testing.expectEqual(graph.EdgeKind.calls, neighbor.kind);

    const capped = try neighbors(&decoded, testing.allocator, array_list, 1, &.{}, 5);
    defer deinitNeighbors(testing.allocator, capped);
    try testing.expectEqual(@as(usize, 5), capped.len);

    // Determinism on the real graph.
    const again = try neighbors(&decoded, testing.allocator, array_list, 1, &.{}, 5);
    defer deinitNeighbors(testing.allocator, again);
    try testing.expectEqual(capped.len, again.len);
    for (capped, again) |a, b| {
        try testing.expectEqual(a.node, b.node);
        try testing.expectEqual(a.kind, b.kind);
        try testing.expectEqualStrings(a.evidence, b.evidence);
    }

    // --- path: 1-hop, 2-hop, and beyond max-depth ---
    const null_node = g.byId("lang:null") orelse return error.TestUnexpectedResult;
    var one_hop = (try path(&decoded, testing.allocator, optionals, null_node, 1)) orelse return error.TestUnexpectedResult;
    defer deinitPath(testing.allocator, &one_hop);
    try testing.expectEqualSlices(u32, &.{ optionals, null_node }, one_hop.nodes);
    try testing.expectEqualSlices(graph.EdgeKind, &.{.contains}, one_hop.kinds);

    const example = g.byId("example:lang:null:384") orelse return error.TestUnexpectedResult;
    var two_hop = (try path(&decoded, testing.allocator, optionals, example, 2)) orelse return error.TestUnexpectedResult;
    defer deinitPath(testing.allocator, &two_hop);
    try testing.expectEqualSlices(u32, &.{ optionals, null_node, example }, two_hop.nodes);
    try testing.expectEqualSlices(graph.EdgeKind, &.{ .contains, .documents }, two_hop.kinds);

    try testing.expect((try path(&decoded, testing.allocator, optionals, example, 1)) == null);
    try testing.expect((try path(&decoded, testing.allocator, optionals, example, 0)) == null);

    // --- examplesFor on the real artifact ---
    const examples = try examplesFor(&decoded, testing.allocator, optionals, 0);
    defer testing.allocator.free(examples);
    try testing.expectEqual(@as(usize, 5), examples.len);
    try expectSortedUnique(examples);
    for (examples) |idx| {
        try testing.expectEqual(graph.NodeKind.example, g.nodes.items[idx].kind);
    }
    const first_example = try examplesFor(&decoded, testing.allocator, optionals, 1);
    defer testing.allocator.free(first_example);
    try testing.expectEqualSlices(u32, examples[0..1], first_example);
}
