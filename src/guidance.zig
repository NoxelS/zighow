//! Guidance extraction: decision and warning sentences from official prose.
//!
//! Only prose from the pinned language reference becomes guidance. A
//! sentence qualifies when it contains one of the decision markers ("prefer",
//! "avoid", "instead", "if you need", "use when", "do not use", "better",
//! "note that", "warning"), matched case-insensitively. The exact sentence
//! is preserved verbatim — never paraphrased — with its section provenance
//! and source location, and linked to the section it describes by a
//! `guidance_for` edge. Guidance node ids are `guidance:<heading-id>:<ordinal>`
//! with a per-section ordinal; the edge targets the section node
//! `lang:<heading-id>`.
//!
//! `source_line` is the section heading's line, not the sentence's: the
//! language-reference bodies arrive whitespace-collapsed (Task 2), which
//! erases the line boundaries inside a body, so sentence-level locations
//! are not recoverable without re-walking the HTML.

const std = @import("std");
const graph = @import("graph.zig");
const langref = @import("langref.zig");

/// One extracted guidance sentence. `sentence` borrows the language
/// reference body it came from; `section_index` and `ordinal` locate it.
pub const Found = struct {
    section_index: u32,
    ordinal: u32,
    sentence: []const u8,
};

pub const Error = error{
    /// A guidance sentence's section has no `lang:<id>` node in the graph.
    MissingSection,
};

/// The decision/warning markers, in canonical order.
pub const markers = [_][]const u8{
    "prefer",
    "avoid",
    "instead",
    "if you need",
    "use when",
    "do not use",
    "better",
    "note that",
    "warning",
};

/// Splits every section body into guidance sentences, in section order and
/// sentence order. The result is owned by `allocator`; each `sentence`
/// borrows the section body it came from.
pub fn findSentences(allocator: std.mem.Allocator, language: *const langref.LanguageReference) ![]Found {
    var found = std.ArrayList(Found).empty;
    errdefer found.deinit(allocator);

    for (language.sections, 0..) |section, section_index| {
        var ordinal: u32 = 0;
        var rest: []const u8 = section.body;
        while (rest.len != 0) {
            const sentence = nextSentence(rest) orelse break;
            rest = rest[sentence.end..];
            if (containsMarker(sentence.text)) {
                try found.append(allocator, .{
                    .section_index = @intCast(section_index),
                    .ordinal = ordinal,
                    .sentence = sentence.text,
                });
                ordinal += 1;
            }
        }
    }
    return found.toOwnedSlice(allocator);
}

/// Mints one guidance node per found sentence (`guidance:<heading-id>:<ordinal>`)
/// and one `guidance_for` edge to the section node `lang:<heading-id>`.
/// Returns the number of nodes.
pub fn mint(g: *graph.Graph, language: *const langref.LanguageReference, found: []const Found) !usize {
    for (found) |item| {
        const section = language.sections[item.section_index];
        const id = try std.fmt.allocPrint(
            g.allocator,
            "guidance:{s}:{d}",
            .{ section.id, item.ordinal },
        );
        defer g.allocator.free(id);
        const node_idx = try g.addNode(.{
            .id = id,
            .kind = .guidance,
            .title = item.sentence,
            .body = item.sentence,
            .source_path = "langref.html",
            // The heading's line: bodies arrive whitespace-collapsed, so
            // sentence-level line numbers are not recoverable (see module
            // doc).
            .source_line = @intCast(section.source_line),
            .provenance = "docs",
        });

        const section_id = try std.fmt.allocPrint(g.allocator, "lang:{s}", .{section.id});
        defer g.allocator.free(section_id);
        const section_idx = g.byId(section_id) orelse return Error.MissingSection;
        try g.addEdge(node_idx, section_idx, .guidance_for, 1.0, section_id);
    }
    return found.len;
}

/// One sentence split out of a body: the verbatim sentence text and how
/// many bytes of the input it consumed.
const Sentence = struct { text: []const u8, end: usize };

/// The first sentence of `text`, or `null` when nothing remains. A sentence
/// ends after `.`, `!`, or `?` when the next character is a space or the
/// text ends; a terminator followed by anything else (a decimal point, for
/// example) does not split.
fn nextSentence(text: []const u8) ?Sentence {
    var start: usize = 0;
    while (start < text.len and (text[start] == ' ' or text[start] == '\t' or text[start] == '\n' or text[start] == '\r')) {
        start += 1;
    }
    if (start == text.len) return null;
    const trimmed = text[start..];
    var i: usize = 0;
    while (i < trimmed.len) : (i += 1) {
        const c = trimmed[i];
        if (c != '.' and c != '!' and c != '?') continue;
        const next = i + 1;
        if (next < trimmed.len and trimmed[next] != ' ') continue;
        return .{
            .text = std.mem.trimEnd(u8, trimmed[0..next], " \t"),
            .end = start + next,
        };
    }
    return .{ .text = std.mem.trimEnd(u8, trimmed, " \t\n\r"), .end = text.len };
}

/// Whether `sentence` contains any marker, case-insensitively.
fn containsMarker(sentence: []const u8) bool {
    for (markers) |marker| {
        if (containsIgnoreCase(sentence, marker)) return true;
    }
    return false;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    var start: usize = 0;
    while (start + needle.len <= haystack.len) {
        var match = true;
        for (needle, 0..) |nc, i| {
            if (std.ascii.toLower(haystack[start + i]) != std.ascii.toLower(nc)) {
                match = false;
                break;
            }
        }
        if (match) return true;
        start += 1;
    }
    return false;
}

const testing = std.testing;

/// A two-section language reference: one prose-dense section, one without
/// decision markers. Strings are owned so `LanguageReference.deinit` works.
fn fixtureLanguage(allocator: std.mem.Allocator) !langref.LanguageReference {
    const sections = try allocator.alloc(langref.Section, 2);
    sections[0] = .{
        .id = try allocator.dupe(u8, "Optionals"),
        .title = try allocator.dupe(u8, "Optionals"),
        .level = 2,
        .body = try allocator.dupe(
            u8,
            "An optional may be null. Prefer explicit unwrapping over blind casts. Note that orelse supplies a default value.",
        ),
        .children = &.{},
        .example_ids = &.{},
        .source_line = 10,
    };
    sections[1] = .{
        .id = try allocator.dupe(u8, "Plain"),
        .title = try allocator.dupe(u8, "Plain"),
        .level = 2,
        .body = try allocator.dupe(u8, "Nothing to decide here."),
        .children = &.{},
        .example_ids = &.{},
        .source_line = 20,
    };
    return .{
        .sections = sections,
        .examples = &.{},
        .grammar_text = "",
        .diagnostics = &.{},
        .allocator = allocator,
    };
}

fn fixtureGraph(allocator: std.mem.Allocator) !graph.Graph {
    var g = graph.Graph.init(allocator);
    errdefer g.deinit();
    _ = try g.addNode(.{ .id = "lang:Optionals", .kind = .section, .title = "Optionals", .source_path = "langref.html" });
    _ = try g.addNode(.{ .id = "lang:Plain", .kind = .section, .title = "Plain", .source_path = "langref.html" });
    return g;
}

test "guidance: extracts exact marker sentences in order" {
    var lang = try fixtureLanguage(testing.allocator);
    defer lang.deinit();

    const found = try findSentences(testing.allocator, &lang);
    defer testing.allocator.free(found);
    try testing.expectEqual(@as(usize, 2), found.len);
    try testing.expectEqual(@as(u32, 0), found[0].section_index);
    try testing.expectEqual(@as(u32, 0), found[0].ordinal);
    try testing.expectEqualStrings("Prefer explicit unwrapping over blind casts.", found[0].sentence);
    try testing.expectEqual(@as(u32, 1), found[1].ordinal);
    try testing.expectEqualStrings("Note that orelse supplies a default value.", found[1].sentence);
}

test "guidance: mints nodes and guidance_for edges to the section" {
    var lang = try fixtureLanguage(testing.allocator);
    defer lang.deinit();
    var g = try fixtureGraph(testing.allocator);
    defer g.deinit();

    const found = try findSentences(testing.allocator, &lang);
    defer testing.allocator.free(found);
    const count = try mint(&g, &lang, found);
    try testing.expectEqual(@as(usize, 2), count);

    try testing.expect(g.byId("guidance:Optionals:0") != null);
    try testing.expect(g.byId("guidance:Optionals:1") != null);
    // No guidance at all for the marker-free section.
    try testing.expect(g.byId("guidance:Plain:0") == null);

    // The stored sentence is verbatim and the edge points at the section.
    const node_idx = g.byId("guidance:Optionals:0").?;
    try testing.expectEqualStrings("Prefer explicit unwrapping over blind casts.", g.nodes.items[node_idx].body.?);
    var edge_found = false;
    for (g.edges.items) |edge| {
        if (edge.kind == .guidance_for and edge.src == node_idx) {
            try testing.expectEqualStrings("lang:Optionals", g.nodes.items[edge.dst].id);
            edge_found = true;
        }
    }
    try testing.expect(edge_found);
    try g.validate();
    try testing.expectEqual(@as(usize, 0), g.issues.items.len);
}
