//! Typed knowledge graph model and validation for zighow.
//!
//! The graph is pure storage and invariant enforcement: it owns nodes and
//! edges, rejects structural violations at insertion time, and reports
//! non-fatal content issues on demand. It knows nothing about encoding
//! (`Artifact` belongs to the serializer, Task 9) and nothing about how
//! nodes are assembled from the corpus (Task 7).
//!
//! Invariants enforced at insertion (fatal errors):
//! - Node ids are unique (`error.DuplicateNode`) and non-empty
//!   (`error.EmptyId`); titles are non-empty (`error.EmptyTitle`).
//! - Aliases are unique across the whole graph, including within one node,
//!   and may not equal the node's own id (`error.DuplicateAlias`). The
//!   shared namespace holds in both directions: a new canonical id may
//!   not shadow an existing alias either (`error.DuplicateAlias`).
//! - Edge endpoints reference existing nodes (`error.MissingTarget`).
//! - No duplicate edges: same `(src, dst, kind, evidence)`; `weight` is an
//!   attribute, not part of edge identity (`error.DuplicateEdge`).
//!
//! Invariants reported non-fatally by `validate` (into `issues`):
//! - Every non-builtin node has a `source_path`.
//! - Every example node has exactly one outgoing `example_of` edge to its
//!   owner; the owner must be a symbol, section, module, or note, and the
//!   edge may not target the example itself.
//!
//! Nodes keep insertion order and receive sequential `u32` ids. Edges are
//! stored in insertion order; `sortedEdges` returns a copy ordered by
//! `(src, kind, dst, evidence)` for deterministic output. The graph owns
//! every string it stores: `addNode`/`addEdge` deep-copy their inputs, so
//! callers may pass temporary memory.

const std = @import("std");

/// The typed role of a node. Phase 1 keeps the full vocabulary even though
/// later tasks only populate part of it; the tags are part of the wire
/// contract and must not be reordered.
pub const NodeKind = enum(u8) {
    section,
    grammar,
    module,
    symbol,
    example,
    guidance,
    concept,
    note,
    builtin,
    external,
};

/// The typed relationship between two nodes. Tag order is part of the wire
/// contract and must not be reordered.
pub const EdgeKind = enum(u8) {
    contains,
    documents,
    references,
    calls,
    uses_type,
    returns,
    member_of,
    example_of,
    grammar_ref,
    grammar_example,
    concept_map,
    alternative_to,
    prefer_over,
    requires,
    warns,
    see_also,
    guidance_for,
    curated_for,
};

/// One graph node. All strings are borrowed from the caller when the node
/// is constructed; `Graph.addNode` deep-copies everything it stores, so the
/// caller may pass stack or temporary memory.
pub const Node = struct {
    /// Canonical, globally unique identifier (e.g. `lang:A`,
    /// `std.array_list.ArrayList.append`).
    id: []const u8,
    kind: NodeKind,
    title: []const u8,
    qualified_name: ?[]const u8 = null,
    summary: ?[]const u8 = null,
    body: ?[]const u8 = null,
    signature_text: ?[]const u8 = null,
    source_url: ?[]const u8 = null,
    source_path: ?[]const u8 = null,
    source_line: ?u32 = null,
    /// Exported alias paths (e.g. `std.ArrayList.append`); every alias must
    /// be unique across the whole graph.
    aliases: []const []const u8 = &.{},
    provenance: ?[]const u8 = null,
};

/// One directed, weighted, evidenced edge between two node indices.
pub const Edge = struct {
    src: u32,
    dst: u32,
    kind: EdgeKind,
    weight: f32,
    evidence: []const u8,
};

/// One non-fatal validation finding. `node_id` names the offending node.
pub const Issue = struct {
    node_id: []const u8,
    message: []const u8,
};

/// Edge identity for duplicate detection. `weight` is deliberately not
/// part of the key: two edges that differ only in weight are duplicates,
/// because the deterministic sort order `(src, kind, dst, evidence)` would
/// otherwise leave their relative order undefined.
const EdgeKey = struct {
    src: u32,
    dst: u32,
    kind: EdgeKind,
    evidence: []const u8,
};

const EdgeKeyContext = struct {
    pub fn hash(_: @This(), key: EdgeKey) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&key.src));
        h.update(std.mem.asBytes(&key.dst));
        h.update(&[_]u8{@backingInt(key.kind)});
        h.update(key.evidence);
        return h.final();
    }

    pub fn eql(_: @This(), a: EdgeKey, b: EdgeKey) bool {
        return a.src == b.src and
            a.dst == b.dst and
            a.kind == b.kind and
            std.mem.eql(u8, a.evidence, b.evidence);
    }
};

pub const Graph = struct {
    allocator: std.mem.Allocator,
    nodes: std.ArrayList(Node) = .empty,
    edges: std.ArrayList(Edge) = .empty,
    issues: std.ArrayList(Issue) = .empty,
    id_index: std.StringHashMap(u32),
    alias_index: std.StringHashMap(u32),
    edge_set: std.HashMap(EdgeKey, void, EdgeKeyContext, std.hash_map.default_max_load_percentage),

    pub fn init(allocator: std.mem.Allocator) Graph {
        return .{
            .allocator = allocator,
            .id_index = std.StringHashMap(u32).init(allocator),
            .alias_index = std.StringHashMap(u32).init(allocator),
            .edge_set = std.HashMap(EdgeKey, void, EdgeKeyContext, std.hash_map.default_max_load_percentage).init(allocator),
        };
    }

    pub fn deinit(self: *Graph) void {
        for (self.nodes.items) |node| self.freeNodeStrings(node);
        self.nodes.deinit(self.allocator);
        for (self.edges.items) |edge| self.allocator.free(edge.evidence);
        self.edges.deinit(self.allocator);
        for (self.issues.items) |issue| {
            self.allocator.free(issue.node_id);
            self.allocator.free(issue.message);
        }
        self.issues.deinit(self.allocator);
        self.id_index.deinit();
        self.alias_index.deinit();
        self.edge_set.deinit();
    }

    pub fn addNode(self: *Graph, node: Node) !u32 {
        if (node.id.len == 0) return error.EmptyId;
        if (node.title.len == 0) return error.EmptyTitle;
        if (self.id_index.contains(node.id)) return error.DuplicateNode;
        // The shared id/alias namespace also holds in reverse: a new
        // canonical id may not shadow an existing alias, or `byId` would
        // resolve one string to two different nodes.
        if (self.alias_index.contains(node.id)) return error.DuplicateAlias;
        for (node.aliases, 0..) |alias, i| {
            // Aliases share the id namespace: an alias may not equal the
            // node's own id, shadow any other node's canonical id, another
            // alias, or a sibling alias.
            if (std.mem.eql(u8, alias, node.id)) return error.DuplicateAlias;
            if (self.alias_index.contains(alias) or self.id_index.contains(alias)) {
                return error.DuplicateAlias;
            }
            for (node.aliases[0..i]) |earlier| {
                if (std.mem.eql(u8, earlier, alias)) return error.DuplicateAlias;
            }
        }
        const idx: u32 = @intCast(self.nodes.items.len);
        const owned = try self.dupNode(node);
        errdefer self.freeNodeStrings(owned);
        try self.nodes.append(self.allocator, owned);
        errdefer _ = self.nodes.pop();
        errdefer {
            _ = self.id_index.remove(owned.id);
            for (owned.aliases) |alias| _ = self.alias_index.remove(alias);
        }
        try self.id_index.put(owned.id, idx);
        for (owned.aliases) |alias| try self.alias_index.put(alias, idx);
        return idx;
    }

    pub fn addEdge(self: *Graph, src: u32, dst: u32, kind: EdgeKind, weight: f32, evidence: []const u8) !void {
        if (src >= self.nodes.items.len or dst >= self.nodes.items.len) return error.MissingTarget;
        if (self.edge_set.contains(.{ .src = src, .dst = dst, .kind = kind, .evidence = evidence })) {
            return error.DuplicateEdge;
        }
        const owned_evidence = try self.allocator.dupe(u8, evidence);
        errdefer self.allocator.free(owned_evidence);
        try self.edges.append(self.allocator, .{
            .src = src,
            .dst = dst,
            .kind = kind,
            .weight = weight,
            .evidence = owned_evidence,
        });
        errdefer _ = self.edges.pop();
        try self.edge_set.put(.{ .src = src, .dst = dst, .kind = kind, .evidence = owned_evidence }, {});
    }

    /// Runs the non-fatal invariant checks and rebuilds `issues` in node
    /// insertion order. Fatal invariants are enforced by `addNode`/`addEdge`,
    /// never here.
    pub fn validate(self: *Graph) !void {
        for (self.issues.items) |issue| {
            self.allocator.free(issue.node_id);
            self.allocator.free(issue.message);
        }
        self.issues.clearRetainingCapacity();

        for (self.nodes.items, 0..) |node, idx| {
            if (node.kind != .builtin and node.source_path == null) {
                try self.addIssue(node.id, "non-builtin node has no source_path");
            }
            if (node.kind == .example) {
                var owners: u32 = 0;
                for (self.edges.items) |edge| {
                    if (edge.kind != .example_of or edge.src != idx) continue;
                    if (edge.dst == idx) {
                        try self.addIssue(node.id, "example_of edge targets the example itself");
                        continue;
                    }
                    const target = self.nodes.items[edge.dst];
                    if (!isOwnerKind(target.kind)) {
                        const message = try std.fmt.allocPrint(
                            self.allocator,
                            "example_of target '{s}' has kind {s}; owners must be symbol, section, module, or note",
                            .{ target.id, @tagName(target.kind) },
                        );
                        defer self.allocator.free(message);
                        try self.addIssue(node.id, message);
                        continue;
                    }
                    owners += 1;
                }
                if (owners != 1) {
                    const message = try std.fmt.allocPrint(
                        self.allocator,
                        "example has {d} valid example_of owner edges; expected exactly 1",
                        .{owners},
                    );
                    defer self.allocator.free(message);
                    try self.addIssue(node.id, message);
                }
            }
        }
    }

    /// Resolves `id` against canonical node ids and export aliases; both
    /// namespaces are unique across the graph, so a hit names one node.
    /// Returns `null` when neither index knows `id`.
    pub fn byId(self: *const Graph, id: []const u8) ?u32 {
        if (self.id_index.get(id)) |idx| return idx;
        return self.alias_index.get(id);
    }

    /// Counts edges whose endpoints reference missing nodes. `addEdge`
    /// rejects such edges at insertion, so a graph built through the public
    /// API always reports zero; the count guards the invariant for callers
    /// that inspect a graph after the fact.
    pub fn danglingEdgeCount(self: *const Graph) usize {
        const node_count = self.nodes.items.len;
        var count: usize = 0;
        for (self.edges.items) |edge| {
            if (edge.src >= node_count or edge.dst >= node_count) count += 1;
        }
        return count;
    }

    /// Kinds that may own an example through an `example_of` edge.
    fn isOwnerKind(kind: NodeKind) bool {
        return kind == .symbol or kind == .section or kind == .module or kind == .note;
    }

    /// Returns a copy of the edges sorted by `(src, kind, dst, evidence)`
    /// for deterministic output. The copy is shallow: `evidence` slices
    /// still point into graph-owned memory and stay valid until `deinit`.
    /// The caller owns the returned slice and must free it with
    /// `allocator`. Takes a `*const` graph so read-only consumers such as
    /// the serializer and the JSONL export can use it.
    pub fn sortedEdges(self: *const Graph) ![]Edge {
        const sorted = try self.allocator.alloc(Edge, self.edges.items.len);
        @memcpy(sorted, self.edges.items);
        std.mem.sort(Edge, sorted, {}, edgeLessThan);
        return sorted;
    }

    fn edgeLessThan(_: void, a: Edge, b: Edge) bool {
        if (a.src != b.src) return a.src < b.src;
        if (a.kind != b.kind) return @backingInt(a.kind) < @backingInt(b.kind);
        if (a.dst != b.dst) return a.dst < b.dst;
        return std.mem.order(u8, a.evidence, b.evidence) == .lt;
    }

    fn addIssue(self: *Graph, node_id: []const u8, message: []const u8) !void {
        const id_copy = try self.allocator.dupe(u8, node_id);
        errdefer self.allocator.free(id_copy);
        const message_copy = try self.allocator.dupe(u8, message);
        errdefer self.allocator.free(message_copy);
        try self.issues.append(self.allocator, .{ .node_id = id_copy, .message = message_copy });
    }

    /// Deep-copies every string of `node`. On any allocation failure the
    /// partial copies are freed and `error.OutOfMemory` is returned.
    fn dupNode(self: *Graph, node: Node) !Node {
        var owned: Node = .{ .id = "", .kind = node.kind, .title = "" };
        owned.source_line = node.source_line;
        owned.id = try self.allocator.dupe(u8, node.id);
        errdefer self.allocator.free(owned.id);
        owned.title = try self.allocator.dupe(u8, node.title);
        errdefer self.allocator.free(owned.title);
        owned.qualified_name = try self.dupOptional(node.qualified_name);
        errdefer if (owned.qualified_name) |s| self.allocator.free(s);
        owned.summary = try self.dupOptional(node.summary);
        errdefer if (owned.summary) |s| self.allocator.free(s);
        owned.body = try self.dupOptional(node.body);
        errdefer if (owned.body) |s| self.allocator.free(s);
        owned.signature_text = try self.dupOptional(node.signature_text);
        errdefer if (owned.signature_text) |s| self.allocator.free(s);
        owned.source_url = try self.dupOptional(node.source_url);
        errdefer if (owned.source_url) |s| self.allocator.free(s);
        owned.source_path = try self.dupOptional(node.source_path);
        errdefer if (owned.source_path) |s| self.allocator.free(s);
        owned.provenance = try self.dupOptional(node.provenance);
        errdefer if (owned.provenance) |s| self.allocator.free(s);
        if (node.aliases.len != 0) {
            const alias_copies = try self.allocator.alloc([]const u8, node.aliases.len);
            owned.aliases = alias_copies;
            errdefer self.allocator.free(alias_copies);
            var copied: usize = 0;
            errdefer {
                for (alias_copies[0..copied]) |alias| self.allocator.free(alias);
            }
            for (node.aliases) |alias| {
                alias_copies[copied] = try self.allocator.dupe(u8, alias);
                copied += 1;
            }
        }
        return owned;
    }

    fn dupOptional(self: *Graph, value: ?[]const u8) !?[]const u8 {
        const s = value orelse return null;
        return try self.allocator.dupe(u8, s);
    }

    fn freeNodeStrings(self: *Graph, node: Node) void {
        if (node.id.len != 0) self.allocator.free(node.id);
        if (node.title.len != 0) self.allocator.free(node.title);
        if (node.qualified_name) |s| self.allocator.free(s);
        if (node.summary) |s| self.allocator.free(s);
        if (node.body) |s| self.allocator.free(s);
        if (node.signature_text) |s| self.allocator.free(s);
        if (node.source_url) |s| self.allocator.free(s);
        if (node.source_path) |s| self.allocator.free(s);
        if (node.provenance) |s| self.allocator.free(s);
        for (node.aliases) |alias| self.allocator.free(alias);
        if (node.aliases.len != 0) self.allocator.free(node.aliases);
    }
};

const testing = std.testing;

test "duplicate canonical id is rejected" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    _ = try g.addNode(.{ .id = "lang:A", .kind = .section, .title = "A" });
    try testing.expectError(error.DuplicateNode, g.addNode(.{ .id = "lang:A", .kind = .section, .title = "A" }));
}

test "dangling edge is rejected" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    _ = try g.addNode(.{ .id = "a", .kind = .section, .title = "A" });
    try testing.expectError(error.MissingTarget, g.addEdge(0, 9, .contains, 1.0, ""));
}

test "nodes keep insertion order and return sequential ids" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    const a = try g.addNode(.{ .id = "b", .kind = .section, .title = "B" });
    const b = try g.addNode(.{ .id = "a", .kind = .section, .title = "A" });
    try testing.expectEqual(@as(u32, 0), a);
    try testing.expectEqual(@as(u32, 1), b);
    try testing.expectEqualStrings("b", g.nodes.items[0].id);
    try testing.expectEqualStrings("a", g.nodes.items[1].id);
}

test "duplicate edge is rejected" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    _ = try g.addNode(.{ .id = "a", .kind = .section, .title = "A", .source_path = "a.zig" });
    _ = try g.addNode(.{ .id = "b", .kind = .section, .title = "B", .source_path = "b.zig" });
    try g.addEdge(0, 1, .contains, 1.0, "evidence");
    try testing.expectError(error.DuplicateEdge, g.addEdge(0, 1, .contains, 1.0, "evidence"));
}

test "edge weight does not distinguish duplicates" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    _ = try g.addNode(.{ .id = "a", .kind = .section, .title = "A", .source_path = "a.zig" });
    _ = try g.addNode(.{ .id = "b", .kind = .section, .title = "B", .source_path = "b.zig" });
    try g.addEdge(0, 1, .contains, 1.0, "e");
    try testing.expectError(error.DuplicateEdge, g.addEdge(0, 1, .contains, 2.0, "e"));
}

test "same endpoints with different kind or evidence are allowed" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    _ = try g.addNode(.{ .id = "a", .kind = .section, .title = "A", .source_path = "a.zig" });
    _ = try g.addNode(.{ .id = "b", .kind = .section, .title = "B", .source_path = "b.zig" });
    try g.addEdge(0, 1, .contains, 1.0, "e");
    try g.addEdge(0, 1, .references, 1.0, "e");
    try g.addEdge(0, 1, .contains, 1.0, "other");
}

test "duplicate alias is rejected" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    _ = try g.addNode(.{ .id = "std.array_list", .kind = .module, .title = "array_list", .source_path = "std/array_list.zig" });
    const dup = g.addNode(.{ .id = "std.ArrayList", .kind = .module, .title = "ArrayList", .source_path = "std.zig", .aliases = &.{"std.array_list"} });
    try testing.expectError(error.DuplicateAlias, dup);
}

test "alias repeated inside one node is rejected" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    const dup = g.addNode(.{ .id = "std.ArrayList", .kind = .module, .title = "ArrayList", .source_path = "std.zig", .aliases = &.{ "std.array_list", "std.array_list" } });
    try testing.expectError(error.DuplicateAlias, dup);
}

test "alias equal to own id is rejected" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    const dup = g.addNode(.{ .id = "std.foo", .kind = .symbol, .title = "foo", .source_path = "std/foo.zig", .aliases = &.{"std.foo"} });
    try testing.expectError(error.DuplicateAlias, dup);
}

test "empty id or title is rejected" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    try testing.expectError(error.EmptyId, g.addNode(.{ .id = "", .kind = .section, .title = "A" }));
    try testing.expectError(error.EmptyTitle, g.addNode(.{ .id = "a", .kind = .section, .title = "" }));
}

test "non-builtin node without source path is reported" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    _ = try g.addNode(.{ .id = "lang:A", .kind = .section, .title = "A" });
    try g.validate();
    try testing.expectEqual(@as(usize, 1), g.issues.items.len);
    try testing.expectEqualStrings("lang:A", g.issues.items[0].node_id);
}

test "builtin node without source path is not reported" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    _ = try g.addNode(.{ .id = "builtin:@typeOf", .kind = .builtin, .title = "@typeOf" });
    try g.validate();
    try testing.expectEqual(@as(usize, 0), g.issues.items.len);
}

test "example without owner edge is reported" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    _ = try g.addNode(.{ .id = "ex:1", .kind = .example, .title = "example", .source_path = "example.zig" });
    try g.validate();
    try testing.expectEqual(@as(usize, 1), g.issues.items.len);
    try testing.expectEqualStrings("ex:1", g.issues.items[0].node_id);
}

test "example with exactly one owner edge is not reported" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    _ = try g.addNode(.{ .id = "std.foo", .kind = .symbol, .title = "foo", .source_path = "std/foo.zig" });
    _ = try g.addNode(.{ .id = "ex:1", .kind = .example, .title = "example", .source_path = "example.zig" });
    try g.addEdge(1, 0, .example_of, 1.0, "");
    try g.validate();
    try testing.expectEqual(@as(usize, 0), g.issues.items.len);
}

test "example with two owner edges is reported" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    _ = try g.addNode(.{ .id = "std.foo", .kind = .symbol, .title = "foo", .source_path = "std/foo.zig" });
    _ = try g.addNode(.{ .id = "std.bar", .kind = .symbol, .title = "bar", .source_path = "std/bar.zig" });
    _ = try g.addNode(.{ .id = "ex:1", .kind = .example, .title = "example", .source_path = "example.zig" });
    try g.addEdge(2, 0, .example_of, 1.0, "");
    try g.addEdge(2, 1, .example_of, 1.0, "");
    try g.validate();
    try testing.expectEqual(@as(usize, 1), g.issues.items.len);
    try testing.expectEqualStrings("ex:1", g.issues.items[0].node_id);
}

test "example_of self-edge is reported" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    _ = try g.addNode(.{ .id = "ex:1", .kind = .example, .title = "example", .source_path = "example.zig" });
    try g.addEdge(0, 0, .example_of, 1.0, "");
    try g.validate();
    try testing.expectEqual(@as(usize, 2), g.issues.items.len);
    try testing.expectEqualStrings("example_of edge targets the example itself", g.issues.items[0].message);
    try testing.expectEqualStrings("example has 0 valid example_of owner edges; expected exactly 1", g.issues.items[1].message);
}

test "example_of edge to non-owner kind is reported" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    _ = try g.addNode(.{ .id = "ex:1", .kind = .example, .title = "example", .source_path = "example.zig" });
    _ = try g.addNode(.{ .id = "std.ext", .kind = .external, .title = "ext", .source_path = "ext.zig" });
    try g.addEdge(0, 1, .example_of, 1.0, "");
    try g.validate();
    try testing.expectEqual(@as(usize, 2), g.issues.items.len);
    try testing.expectEqualStrings("example_of target 'std.ext' has kind external; owners must be symbol, section, module, or note", g.issues.items[0].message);
    try testing.expectEqualStrings("example has 0 valid example_of owner edges; expected exactly 1", g.issues.items[1].message);
}

test "example_of owner kinds symbol, section, module, note are accepted" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    _ = try g.addNode(.{ .id = "ex:1", .kind = .example, .title = "e1", .source_path = "e1.zig" });
    _ = try g.addNode(.{ .id = "ex:2", .kind = .example, .title = "e2", .source_path = "e2.zig" });
    _ = try g.addNode(.{ .id = "ex:3", .kind = .example, .title = "e3", .source_path = "e3.zig" });
    _ = try g.addNode(.{ .id = "ex:4", .kind = .example, .title = "e4", .source_path = "e4.zig" });
    _ = try g.addNode(.{ .id = "sym", .kind = .symbol, .title = "sym", .source_path = "sym.zig" });
    _ = try g.addNode(.{ .id = "sec", .kind = .section, .title = "sec", .source_path = "sec.zig" });
    _ = try g.addNode(.{ .id = "mod", .kind = .module, .title = "mod", .source_path = "mod.zig" });
    _ = try g.addNode(.{ .id = "note", .kind = .note, .title = "note", .source_path = "note.zig" });
    try g.addEdge(0, 4, .example_of, 1.0, "");
    try g.addEdge(1, 5, .example_of, 1.0, "");
    try g.addEdge(2, 6, .example_of, 1.0, "");
    try g.addEdge(3, 7, .example_of, 1.0, "");
    try g.validate();
    try testing.expectEqual(@as(usize, 0), g.issues.items.len);
}

test "byId resolves canonical ids and aliases" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    const idx = try g.addNode(.{
        .id = "std.array_list.ArrayList",
        .kind = .symbol,
        .title = "ArrayList",
        .source_path = "std/array_list.zig",
        .aliases = &.{"std.ArrayList"},
    });
    try testing.expectEqual(idx, g.byId("std.array_list.ArrayList").?);
    try testing.expectEqual(idx, g.byId("std.ArrayList").?);
    try testing.expect(g.byId("std.Nope") == null);
    try testing.expect(g.byId("") == null);
}

test "danglingEdgeCount is zero for a graph built through the public API" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    _ = try g.addNode(.{ .id = "a", .kind = .section, .title = "A", .source_path = "a.zig" });
    _ = try g.addNode(.{ .id = "b", .kind = .symbol, .title = "B", .source_path = "b.zig" });
    try g.addEdge(0, 1, .contains, 1.0, "");
    try testing.expectEqual(@as(usize, 0), g.danglingEdgeCount());
}

test "node id that shadows an existing alias is rejected" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    const a = try g.addNode(.{
        .id = "std.array_list.ArrayList",
        .kind = .symbol,
        .title = "ArrayList",
        .source_path = "std/array_list.zig",
        .aliases = &.{"std.ArrayList"},
    });
    // The alias direction already rejects an alias that shadows a node id;
    // the same shared namespace must hold in reverse: a new canonical id
    // may not shadow an existing alias.
    try testing.expectError(
        error.DuplicateAlias,
        g.addNode(.{ .id = "std.ArrayList", .kind = .symbol, .title = "X", .source_path = "x.zig" }),
    );
    // Nothing was inserted and `byId` stays coherent: the alias still
    // resolves to its own node.
    try testing.expectEqual(@as(usize, 1), g.nodes.items.len);
    try testing.expectEqual(a, g.byId("std.ArrayList").?);
    try testing.expect(g.byId("std.array_list.ArrayList") != null);
}

test "sortedEdges orders by src, kind, dst, evidence" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    const ids = [_][]const u8{ "a", "b", "c", "d" };
    for (ids) |id| {
        _ = try g.addNode(.{ .id = id, .kind = .section, .title = id, .source_path = "x.zig" });
    }
    try g.addEdge(2, 0, .references, 1.0, "z");
    try g.addEdge(0, 1, .contains, 1.0, "b");
    try g.addEdge(0, 1, .contains, 1.0, "a");
    try g.addEdge(1, 2, .calls, 1.0, "c");
    try g.addEdge(0, 1, .references, 1.0, "a");
    const sorted = try g.sortedEdges();
    defer g.allocator.free(sorted);
    try testing.expectEqual(@as(usize, 5), sorted.len);
    try testing.expectEqual(@as(u32, 0), sorted[0].src);
    try testing.expectEqual(EdgeKind.contains, sorted[0].kind);
    try testing.expectEqualStrings("a", sorted[0].evidence);
    try testing.expectEqualStrings("b", sorted[1].evidence);
    try testing.expectEqual(EdgeKind.references, sorted[2].kind);
    try testing.expectEqual(@as(u32, 1), sorted[3].src);
    try testing.expectEqual(@as(u32, 2), sorted[4].src);
}

test "addNode deep-copies its inputs" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    var id_buf = [_]u8{ 'l', 'a', 'n', 'g', ':', 'A' };
    var title_buf = [_]u8{ 'A', '!', '!' };
    var alias_buf = [_]u8{ 's', 't', 'd', '.', 'X' };
    _ = try g.addNode(.{
        .id = id_buf[0..],
        .kind = .section,
        .title = title_buf[0..],
        .qualified_name = "A",
        .summary = "summary",
        .body = "body",
        .signature_text = "signature",
        .source_url = "https://example.invalid/A",
        .source_path = "lang/A.zig",
        .source_line = 42,
        .aliases = &.{alias_buf[0..]},
        .provenance = "langref",
    });
    // Mutating the caller's buffers must not affect the stored copies.
    @memset(&id_buf, 'z');
    @memset(&title_buf, 'z');
    @memset(&alias_buf, 'z');
    const stored = g.nodes.items[0];
    try testing.expectEqualStrings("lang:A", stored.id);
    try testing.expectEqualStrings("A!!", stored.title);
    try testing.expectEqualStrings("std.X", stored.aliases[0]);
    try testing.expectEqualStrings("lang/A.zig", stored.source_path.?);
    try testing.expectEqual(@as(?u32, 42), stored.source_line);
    try testing.expectEqualStrings("langref", stored.provenance.?);
}

test "validate rebuilds issues on every call" {
    var g = Graph.init(testing.allocator);
    defer g.deinit();
    _ = try g.addNode(.{ .id = "lang:A", .kind = .section, .title = "A" });
    try g.validate();
    try g.validate();
    try testing.expectEqual(@as(usize, 1), g.issues.items.len);
    try testing.expectEqualStrings("lang:A", g.issues.items[0].node_id);
}

test "addNode OOM frees partial copies" {
    var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = 2 });
    var g = Graph.init(failing.allocator());
    defer g.deinit();
    try testing.expectError(
        error.OutOfMemory,
        g.addNode(.{ .id = "lang:A", .kind = .section, .title = "A" }),
    );
    try testing.expectEqual(@as(usize, 0), g.nodes.items.len);
}
