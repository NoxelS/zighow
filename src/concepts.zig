//! The curated cross-language concept table (`knowledge/concepts.zon`).
//!
//! Concepts are bridge nodes: one node per cross-language concept, with
//! `concept_map` edges to the graph node ids that express it in Zig. The
//! table is strict ZON parsed by `std.zon.parse`; every target must resolve
//! to an existing graph node or assembly fails — a concept with a dangling
//! target is a broken build, never a silent drop. Concept nodes carry
//! `provenance = curated` and the table itself as `source_path`.

const std = @import("std");
const graph = @import("graph.zig");

/// The committed table assembly reads (relative to the process cwd).
pub const knowledge_path = "knowledge/concepts.zon";

/// One curated cross-language concept.
pub const Concept = struct {
    name: []const u8,
    summary: []const u8,
    /// Graph node ids this concept maps to; every id must resolve.
    targets: []const []const u8,
};

/// The parsed `knowledge/concepts.zon` file.
pub const ConceptFile = struct {
    concepts: []const Concept,
};

/// A parsed file plus the arena backing its strings. Concept strings only
/// need to outlive minting (the graph deep-copies what it stores), so the
/// owner deinits the arena right after minting.
pub const ParsedConcepts = struct {
    value: ConceptFile,
    arena: *std.heap.ArenaAllocator,
    allocator: std.mem.Allocator,

    pub fn deinit(self: *ParsedConcepts) void {
        self.arena.deinit();
        self.allocator.destroy(self.arena);
        self.* = undefined;
    }
};

pub const Error = error{
    /// A concept target does not resolve to a graph node.
    UnresolvedTarget,
};

/// Parses strict ZON text into a `ConceptFile`. Unknown fields and syntax
/// errors are rejected; the returned strings live in the parse arena, which
/// the returned `ParsedConcepts` owns.
pub fn parseFile(allocator: std.mem.Allocator, text: []const u8) !ParsedConcepts {
    // `std.zon.parse` needs a sentinel-terminated buffer it may keep; the
    // parsed values are copied into the arena, so the buffer dies here.
    const sentinel = try allocator.allocSentinel(u8, text.len, 0);
    defer allocator.free(sentinel);
    @memcpy(sentinel, text);

    const arena = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();

    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const value = try std.zon.parse.fromSlice(ConceptFile, .{
        .gpa = allocator,
        .arena = arena.allocator(),
        .source = sentinel,
        .diagnostics = &diagnostics,
    });
    return .{ .value = value, .arena = arena, .allocator = allocator };
}

/// Mints one concept node per concept (`concept:<name>`) and one
/// `concept_map` edge per target. Returns the number of `concept_map`
/// edges. An unresolved target is `error.UnresolvedTarget`.
pub fn mint(g: *graph.Graph, concepts: []const Concept) !usize {
    var mapped: usize = 0;
    for (concepts) |concept| {
        const id = try std.fmt.allocPrint(g.allocator, "concept:{s}", .{concept.name});
        defer g.allocator.free(id);
        const node_idx = try g.addNode(.{
            .id = id,
            .kind = .concept,
            .title = concept.name,
            .summary = concept.summary,
            .source_path = knowledge_path,
            .provenance = "curated",
        });
        for (concept.targets) |target| {
            const dst = g.byId(target) orelse return Error.UnresolvedTarget;
            try g.addEdge(node_idx, dst, .concept_map, 1.0, target);
            mapped += 1;
        }
    }
    return mapped;
}

const testing = std.testing;

const fixture_zon =
    \\.{
    \\    .concepts = .{
    \\        .{
    \\            .name = "interface",
    \\            .summary = "Structural dispatch through tagged unions.",
    \\            .targets = .{ "lang:Tagged-union", "lang:union" },
    \\        },
    \\        .{
    \\            .name = "null",
    \\            .summary = "Absence of a value.",
    \\            .targets = .{ "lang:Optionals" },
    \\        },
    \\    },
    \\}
;

test "concepts: parses a strict concept file" {
    var parsed = try parseFile(testing.allocator, fixture_zon);
    defer parsed.deinit();
    try testing.expectEqual(@as(usize, 2), parsed.value.concepts.len);
    try testing.expectEqualStrings("interface", parsed.value.concepts[0].name);
    try testing.expectEqualStrings("Structural dispatch through tagged unions.", parsed.value.concepts[0].summary);
    try testing.expectEqual(@as(usize, 2), parsed.value.concepts[0].targets.len);
    try testing.expectEqualStrings("lang:Tagged-union", parsed.value.concepts[0].targets[0]);
    try testing.expectEqualStrings("lang:union", parsed.value.concepts[0].targets[1]);
    try testing.expectEqualStrings("null", parsed.value.concepts[1].name);
}

test "concepts: unknown fields are rejected" {
    // A concept carrying a field outside the strict schema must fail the
    // parse rather than silently accept drift.
    const bad = ".{ .concepts = .{ .{ .name = \"x\", .summary = \"s\", .targets = .{}, .extra = 1 } } }";
    try testing.expectError(error.ParseZon, parseFile(testing.allocator, bad));
}

test "concepts: malformed zon is rejected" {
    try testing.expectError(error.ParseZon, parseFile(testing.allocator, ".{ .concepts = "));
    try testing.expectError(error.ParseZon, parseFile(testing.allocator, "not zon at all"));
}

test "concepts: mint fails on an unresolved target" {
    var g = graph.Graph.init(testing.allocator);
    defer g.deinit();
    _ = try g.addNode(.{ .id = "lang:Optionals", .kind = .section, .title = "Optionals", .source_path = "langref.html" });

    var parsed = try parseFile(testing.allocator, fixture_zon);
    defer parsed.deinit();
    // The fixture targets lang:Tagged-union and lang:union, which are absent.
    try testing.expectError(Error.UnresolvedTarget, mint(&g, parsed.value.concepts));
}

test "concepts: mint creates concept nodes and concept_map edges" {
    var g = graph.Graph.init(testing.allocator);
    defer g.deinit();
    const ids = [_][]const u8{ "lang:Tagged-union", "lang:union", "lang:Optionals" };
    for (ids) |id| {
        _ = try g.addNode(.{ .id = id, .kind = .section, .title = id, .source_path = "langref.html" });
    }

    var parsed = try parseFile(testing.allocator, fixture_zon);
    defer parsed.deinit();
    const mapped = try mint(&g, parsed.value.concepts);
    try testing.expectEqual(@as(usize, 3), mapped);

    try testing.expect(g.byId("concept:interface") != null);
    try testing.expect(g.byId("concept:null") != null);
    try g.validate();
    try testing.expectEqual(@as(usize, 0), g.issues.items.len);
}
