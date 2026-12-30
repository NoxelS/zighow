//! Primitive-type and `@` builtin node minting for the knowledge graph.
//!
//! The language reference mints two kinds of builtin nodes: the primitive
//! types named by the assembly plan (`u8` through `comptime_float`), and the
//! `@` builtins that actually appear in the pinned reference prose and
//! examples. Builtin ids are `builtin:<name>`; builtin nodes carry no
//! `source_path` (the graph exempts them) and are provenance `docs`.

const std = @import("std");
const graph = @import("graph.zig");
const langref = @import("langref.zig");

/// The primitive types every assembly mints, in canonical order.
pub const primitive_names = [_][]const u8{
    "u8",    "u16",          "u32",            "u64",     "u128",
    "i8",    "i16",          "i32",            "i64",     "i128",
    "usize", "isize",        "f16",            "f32",     "f64",
    "f128",  "bool",         "void",           "anytype", "noreturn",
    "type",  "comptime_int", "comptime_float",
};

/// Whether `name` is one of the primitive types.
pub fn isPrimitive(name: []const u8) bool {
    for (primitive_names) |primitive| {
        if (std.mem.eql(u8, primitive, name)) return true;
    }
    return false;
}

/// The id a builtin node for `name` carries: `builtin:<name>`.
pub fn idPrefix() []const u8 {
    return "builtin:";
}

/// Mints a builtin node for every primitive type. Returns the node count.
pub fn mintPrimitives(g: *graph.Graph) !usize {
    var count: usize = 0;
    for (primitive_names) |name| {
        const id = try std.fmt.allocPrint(g.allocator, "{s}{s}", .{ idPrefix(), name });
        defer g.allocator.free(id);
        _ = try g.addNode(.{
            .id = id,
            .kind = .builtin,
            .title = name,
            .provenance = "docs",
        });
        count += 1;
    }
    return count;
}

/// Mints a builtin node for every name in `at_builtins` (each already
/// includes its `@`). Returns the node count.
pub fn mintAtBuiltins(g: *graph.Graph, at_builtins: []const []const u8) !usize {
    var count: usize = 0;
    for (at_builtins) |name| {
        const id = try std.fmt.allocPrint(g.allocator, "{s}{s}", .{ idPrefix(), name });
        defer g.allocator.free(id);
        _ = try g.addNode(.{
            .id = id,
            .kind = .builtin,
            .title = name,
            .provenance = "docs",
        });
        count += 1;
    }
    return count;
}

/// Scans the language reference prose and example code for `@name` tokens
/// and returns the distinct names sorted by byte order. The returned slice
/// and every name are owned by `allocator`.
pub fn findAtBuiltins(allocator: std.mem.Allocator, language: *const langref.LanguageReference) ![][]const u8 {
    var names = std.ArrayList([]const u8).empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    var seen = std.StringHashMap(void).init(allocator);
    defer seen.deinit();

    for (language.sections) |section| {
        try scanText(allocator, section.body, &names, &seen);
    }
    for (language.examples) |example| {
        try scanText(allocator, example.code, &names, &seen);
    }

    std.mem.sort([]const u8, names.items, {}, stringLessThan);
    return names.toOwnedSlice(allocator);
}

fn scanText(
    allocator: std.mem.Allocator,
    text: []const u8,
    names: *std.ArrayList([]const u8),
    seen: *std.StringHashMap(void),
) !void {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != '@') {
            i += 1;
            continue;
        }
        var end = i + 1;
        if (end < text.len and isIdentifierStart(text[end])) {
            end += 1;
            while (end < text.len and isIdentifierByte(text[end])) end += 1;
        } else {
            // A bare `@` or `@"quoted"` form: not a mintable builtin name.
            i += 1;
            continue;
        }
        const token = text[i..end];
        if (!seen.contains(token)) {
            try seen.put(token, {});
            try names.append(allocator, try allocator.dupe(u8, token));
        }
        i = end;
    }
}

fn isIdentifierStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

fn isIdentifierByte(c: u8) bool {
    return isIdentifierStart(c) or (c >= '0' and c <= '9');
}

fn stringLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}
