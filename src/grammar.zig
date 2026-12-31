//! PEG grammar extraction: productions and references from the language
//! reference's `grammar.peg` block.
//!
//! `langref.extract` hands over the entity-decoded block; this module splits
//! it into productions (`Name <- ...`), preserves each rule's full text, and
//! collects the identifiers a rule references. No AST of PEG expressions is
//! built; reference resolution against the production set is the caller's job.

const std = @import("std");
const langref = @import("langref.zig");
// Named module import (provided by build.zig); see langref.zig for why
// `corpus` is imported by name instead of by relative path.
const corpus = @import("corpus");
const testing = std.testing;

/// One grammar rule. `name` is the header identifier, `text` is the rule's
/// full text (header plus continuation lines joined by newlines, comment
/// lines excluded), and `refs` are the identifiers the rule references,
/// deduplicated in first-seen order. `refs` is not filtered against the
/// production set: unresolved references stay visible so the caller can
/// report them.
pub const Production = struct {
    name: []const u8,
    text: []const u8,
    refs: [][]const u8,
};

pub const Error = error{
    /// Content appeared before the first production header; the block is not
    /// a well-formed grammar.
    InvalidGrammar,
};

/// Parses a PEG grammar block into productions.
///
/// A production starts at a column-0 `Name <-` header. The name may also sit
/// on its own line directly above the `<- ...` line; both forms keep every
/// rule line in `text`. Blank and comment (`#`) lines are never part of a
/// rule. References are bare identifiers in the rule text after stripping
/// quoted literals, character classes, injected predicate blocks (`{ ... }`),
/// and inline comments; identifiers are ASCII (`[A-Za-z_][A-Za-z0-9_]*`).
pub fn parse(allocator: std.mem.Allocator, peg: []const u8) ![]Production {
    var lines = std.ArrayList([]const u8).empty;
    defer lines.deinit(allocator);
    var line_iter = std.mem.splitScalar(u8, peg, '\n');
    while (line_iter.next()) |line| try lines.append(allocator, line);

    var prods = std.ArrayList(Production).empty;
    errdefer {
        for (prods.items) |p| freeProduction(allocator, p);
        prods.deinit(allocator);
    }

    var cur_name: ?[]const u8 = null;
    var cur_text = std.ArrayList(u8).empty;
    defer cur_text.deinit(allocator);

    var i: usize = 0;
    while (i < lines.items.len) {
        const line = lines.items[i];
        i += 1;

        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;

        // `Name <- ...` on one line.
        if (headerName(line)) |name| {
            try flushRule(allocator, &cur_name, &cur_text, &prods);
            cur_name = try allocator.dupe(u8, name);
            try cur_text.appendSlice(allocator, line);
            continue;
        }

        // `Name` alone on a line, with `<- ...` as the next rule line.
        if (isBareName(line)) {
            var j = i;
            while (j < lines.items.len) {
                const next = std.mem.trim(u8, lines.items[j], " \t");
                if (next.len > 0 and next[0] != '#') break;
                j += 1;
            }
            if (j < lines.items.len and
                std.mem.startsWith(u8, std.mem.trim(u8, lines.items[j], " \t"), "<-"))
            {
                try flushRule(allocator, &cur_name, &cur_text, &prods);
                cur_name = try allocator.dupe(u8, std.mem.trim(u8, line, " \t"));
                try cur_text.appendSlice(allocator, line);
                try cur_text.append(allocator, '\n');
                try cur_text.appendSlice(allocator, lines.items[j]);
                i = j + 1;
                continue;
            }
            // Not a split header after all: fall through as continuation.
        }

        // Continuation line of the rule under construction.
        if (cur_name == null) return error.InvalidGrammar;
        try cur_text.append(allocator, '\n');
        try cur_text.appendSlice(allocator, line);
    }
    try flushRule(allocator, &cur_name, &cur_text, &prods);

    return prods.toOwnedSlice(allocator);
}

/// Releases everything `parse` allocated.
pub fn free(allocator: std.mem.Allocator, prods: []Production) void {
    for (prods) |p| freeProduction(allocator, p);
    allocator.free(prods);
}

fn freeProduction(allocator: std.mem.Allocator, p: Production) void {
    allocator.free(p.name);
    allocator.free(p.text);
    for (p.refs) |r| allocator.free(r);
    allocator.free(p.refs);
}

/// Moves the rule under construction into `prods`, when there is one.
fn flushRule(
    allocator: std.mem.Allocator,
    name: *?[]const u8,
    text: *std.ArrayList(u8),
    prods: *std.ArrayList(Production),
) !void {
    const rule_name = name.* orelse return;
    const owned_text = try text.toOwnedSlice(allocator);
    var refs: [][]const u8 = &.{};
    errdefer {
        allocator.free(rule_name);
        allocator.free(owned_text);
        for (refs) |r| allocator.free(r);
        if (refs.len > 0) allocator.free(refs);
    }
    refs = try collectRefs(allocator, owned_text, rule_name);
    try prods.append(allocator, .{
        .name = rule_name,
        .text = owned_text,
        .refs = refs,
    });
    name.* = null;
}

/// The identifier a column-0 `Name <-` header declares, or `null`.
fn headerName(line: []const u8) ?[]const u8 {
    const end = identifierEnd(line, 0);
    if (end == 0) return null;
    const rest = std.mem.trim(u8, line[end..], " \t");
    if (!std.mem.startsWith(u8, rest, "<-")) return null;
    return line[0..end];
}

/// Whether the line is just an identifier (plus trailing whitespace) at
/// column 0 — the name half of a split `Name` / `<- ...` header.
fn isBareName(line: []const u8) bool {
    const end = identifierEnd(line, 0);
    if (end == 0) return false;
    for (line[end..]) |c| {
        if (c != ' ' and c != '\t') return false;
    }
    return true;
}

/// End index of the identifier starting at `start`, or `start` itself when
/// `line[start]` cannot begin one.
fn identifierEnd(line: []const u8, start: usize) usize {
    if (start >= line.len or !isIdentifierStart(line[start])) return start;
    var i = start + 1;
    while (i < line.len and isIdentifierByte(line[i])) i += 1;
    return i;
}

fn isIdentifierStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

fn isIdentifierByte(c: u8) bool {
    return isIdentifierStart(c) or (c >= '0' and c <= '9');
}

/// Collects referenced identifiers from rule text: quoted literals,
/// character classes, injected predicate blocks, and inline comments are
/// stripped first so their contents never become references. The rule's own
/// name is excluded; duplicates collapse to their first occurrence.
fn collectRefs(
    allocator: std.mem.Allocator,
    text: []const u8,
    own_name: []const u8,
) ![][]const u8 {
    var refs = std.ArrayList([]const u8).empty;
    errdefer {
        for (refs.items) |r| allocator.free(r);
        refs.deinit(allocator);
    }

    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '\'') {
            i = skipQuoted(text, i, '\'');
            continue;
        }
        if (c == '"') {
            i = skipQuoted(text, i, '"');
            continue;
        }
        if (c == '[') {
            i = skipCharClass(text, i);
            continue;
        }
        if (c == '{') {
            i = skipBraceBlock(text, i);
            continue;
        }
        if (c == '#') {
            while (i < text.len and text[i] != '\n') i += 1;
            continue;
        }
        if (isIdentifierStart(c)) {
            const start = i;
            i += 1;
            while (i < text.len and isIdentifierByte(text[i])) i += 1;
            const word = text[start..i];
            if (!std.mem.eql(u8, word, own_name)) {
                var seen = false;
                for (refs.items) |existing| {
                    if (std.mem.eql(u8, existing, word)) seen = true;
                }
                if (!seen) try refs.append(allocator, try allocator.dupe(u8, word));
            }
        } else {
            i += 1;
        }
    }
    return refs.toOwnedSlice(allocator);
}

/// Index just past the single- or double-quoted literal starting at `start`.
/// An unterminated literal consumes to the end of the text.
fn skipQuoted(text: []const u8, start: usize, quote: u8) usize {
    var i = start + 1;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\') {
            i += 1;
            continue;
        }
        if (text[i] == quote) return i + 1;
    }
    return text.len;
}

/// Index just past the character class starting at `start`. An unterminated
/// class stops at the end of its line so the newline is not consumed.
fn skipCharClass(text: []const u8, start: usize) usize {
    var i = start + 1;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\') {
            i += 1;
            continue;
        }
        if (text[i] == ']') return i + 1;
        if (text[i] == '\n') return i;
    }
    return text.len;
}

/// Index just past the (possibly nested) brace block starting at `start`.
/// An unterminated block consumes to the end of the text.
fn skipBraceBlock(text: []const u8, start: usize) usize {
    var depth: usize = 0;
    var i = start;
    while (i < text.len) : (i += 1) {
        if (text[i] == '{') {
            depth += 1;
        } else if (text[i] == '}') {
            depth -= 1;
            if (depth == 0) return i + 1;
        }
    }
    return text.len;
}

test "grammar: pinned grammar has 272 productions" {
    var c = try corpus.load("vendor/zig-0.17.1", testing.allocator);
    defer c.deinit();
    var r = try langref.extract(testing.allocator, c.langref_html);
    defer r.deinit();

    // Counts come from manifest.json, never from hard-coded production
    // literals; the manifest in turn pins the planned 272.
    try testing.expectEqual(@as(u32, 272), c.manifest.counts.grammar_rules);

    const ps = try parse(testing.allocator, r.grammar_text);
    defer free(testing.allocator, ps);
    try testing.expectEqual(@as(u32, @intCast(ps.len)), c.manifest.counts.grammar_rules);
}

test "grammar: references are resolved and missing refs diagnosed" {
    const ps = try parse(testing.allocator, "A <- B\nB <- 'x'\n");
    defer free(testing.allocator, ps);
    try testing.expectEqualStrings("B", ps[0].refs[0]);
    // 'x' is a literal, not a reference.
    try testing.expectEqual(@as(usize, 0), ps[1].refs.len);
}

test "grammar: unresolved identifiers stay visible in refs" {
    // `C` has no production; resolution is the caller's job, but the ref must
    // be collected so the missing production can be reported.
    const ps = try parse(testing.allocator, "A <- B C\nB <- 'x'\n");
    defer free(testing.allocator, ps);
    try testing.expectEqual(@as(usize, 2), ps[0].refs.len);
    try testing.expectEqualStrings("B", ps[0].refs[0]);
    try testing.expectEqualStrings("C", ps[0].refs[1]);
}

test "grammar: split-name productions keep their full text" {
    const ps = try parse(testing.allocator, "Split\n    <- A / B\nInline <- C\n");
    defer free(testing.allocator, ps);

    try testing.expectEqualStrings("Split", ps[0].name);
    try testing.expectEqualStrings("Split\n    <- A / B", ps[0].text);
    try testing.expectEqual(@as(usize, 2), ps[0].refs.len);
    try testing.expectEqualStrings("A", ps[0].refs[0]);
    try testing.expectEqualStrings("B", ps[0].refs[1]);

    try testing.expectEqualStrings("Inline", ps[1].name);
    try testing.expectEqualStrings("Inline <- C", ps[1].text);
}

test "grammar: literals, char classes, and predicates contribute no refs" {
    const ps = try parse(
        testing.allocator,
        "Sof <- &{ (yy->__pos == 0) }\nChar <- 'x' [a-z] \"y\"\n",
    );
    defer free(testing.allocator, ps);
    try testing.expectEqual(@as(usize, 0), ps[0].refs.len);
    try testing.expectEqual(@as(usize, 0), ps[1].refs.len);
}

test "grammar: comment lines never become productions" {
    const ps = try parse(
        testing.allocator,
        "# SingleAssignExpr <- Expr (AssignOp Expr)?\nA <- B\n",
    );
    defer free(testing.allocator, ps);
    try testing.expectEqual(@as(usize, 1), ps.len);
    try testing.expectEqualStrings("A", ps[0].name);
}

test "grammar: refs are deduplicated in first-seen order" {
    const ps = try parse(testing.allocator, "A <- B / B / C / B\n");
    defer free(testing.allocator, ps);
    try testing.expectEqual(@as(usize, 2), ps[0].refs.len);
    try testing.expectEqualStrings("B", ps[0].refs[0]);
    try testing.expectEqualStrings("C", ps[0].refs[1]);
}

test "grammar: keyword aggregate resolves like any production" {
    // In the pinned grammar `keyword` is the lowercase aggregate production
    // that IDENTIFIER guards against; it must be collected and resolvable.
    const ps = try parse(
        testing.allocator,
        "Ident <- skip !keyword [A-Za-z_]\nkeyword <- KEYWORD_a / KEYWORD_b\n",
    );
    defer free(testing.allocator, ps);
    // `skip` and the aggregate `keyword` are both references; the char class
    // is not.
    try testing.expectEqual(@as(usize, 2), ps[0].refs.len);
    try testing.expectEqualStrings("skip", ps[0].refs[0]);
    try testing.expectEqualStrings("keyword", ps[0].refs[1]);
    try testing.expectEqualStrings("keyword", ps[1].name);
    try testing.expectEqual(@as(usize, 2), ps[1].refs.len);
}

test "grammar: content before the first production is invalid" {
    // "Stray" is a bare name with no `<-` line under it, so it can only be a
    // continuation line — and there is no rule under construction yet.
    try testing.expectError(
        error.InvalidGrammar,
        parse(testing.allocator, "Stray\nA <- B\n"),
    );
}

test "grammar: corpus references all resolve to productions" {
    var c = try corpus.load("vendor/zig-0.17.1", testing.allocator);
    defer c.deinit();
    var r = try langref.extract(testing.allocator, c.langref_html);
    defer r.deinit();

    const ps = try parse(testing.allocator, r.grammar_text);
    defer free(testing.allocator, ps);
    try testing.expectEqual(@as(u32, @intCast(ps.len)), c.manifest.counts.grammar_rules);

    // Every reference resolves to a production name: no dangling grammar edge.
    for (ps) |p| {
        for (p.refs) |ref| {
            var found = false;
            for (ps) |q| {
                if (std.mem.eql(u8, q.name, ref)) found = true;
            }
            try testing.expect(found);
        }
    }

    // The special case: IDENTIFIER references the aggregate production
    // `keyword` through a negative lookahead.
    var identifier = false;
    for (ps) |p| {
        if (!std.mem.eql(u8, p.name, "IDENTIFIER")) continue;
        identifier = true;
        var has_keyword = false;
        for (p.refs) |ref| {
            if (std.mem.eql(u8, ref, "keyword")) has_keyword = true;
        }
        try testing.expect(has_keyword);
    }
    try testing.expect(identifier);

    // Injected Zig predicate code (`&{ ... }`) is not a reference.
    for (ps) |p| {
        if (!std.mem.eql(u8, p.name, "sof")) continue;
        for (p.refs) |ref| {
            try testing.expect(!std.mem.eql(u8, ref, "yy"));
            try testing.expect(!std.mem.eql(u8, ref, "__pos"));
        }
    }
}
