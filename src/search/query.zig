//! Phase 2 search module: query parsing, classification, and filters.
//!
//! `parse` trims the raw query, extracts the first `"..."` quoted phrase, and
//! tokenizes with the Phase 1 `index.tokenize` so `ArrayList` and `array_list`
//! behave consistently. Terms are lowercase normalized in query order with
//! duplicates preserved; there is no stemming.

const std = @import("std");
const zhg = @import("zhg");
const graph = zhg.graph;
const index = zhg.index;

pub const Mode = enum { auto, exact, bm25 };

pub const QueryClass = enum { canonical, grammar, builtin, code, natural_language };

pub const Filter = struct {
    kinds: []const graph.NodeKind = &.{},
    module_prefix: ?[]const u8 = null,
};

pub const ParsedQuery = struct {
    raw: []const u8,
    terms: []const []const u8,
    quoted: ?[]const u8,
    class: QueryClass,
};

pub const SearchOptions = struct {
    limit: u32 = 10,
    mode: Mode = .auto,
    filter: Filter = .{},
    expand: bool = false,
};

/// Minimal whitespace set, matching `index.tokenize`'s own definition.
fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 11 or c == 12;
}

fn hasUpper(text: []const u8) bool {
    for (text) |c| {
        if (std.ascii.isUpper(c)) return true;
    }
    return false;
}

fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn isIdentRest(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// A plain Zig identifier: starts with a letter/underscore, then identifier
/// characters only.
fn isIdentifier(text: []const u8) bool {
    if (text.len == 0 or !isIdentStart(text[0])) return false;
    for (text[1..]) |c| {
        if (!isIdentRest(c)) return false;
    }
    return true;
}

/// A dotted path of Zig identifiers (`std.ArrayList`, `std.Build.Cache`).
/// Empty segments and non-identifier segments are rejected.
fn isDottedPath(text: []const u8) bool {
    var start: usize = 0;
    var i: usize = 0;
    var segments: usize = 0;
    while (i <= text.len) : (i += 1) {
        if (i == text.len or text[i] == '.') {
            if (i == start) return false;
            if (!isIdentifier(text[start..i])) return false;
            segments += 1;
            start = i + 1;
        }
    }
    return segments > 0;
}

/// Characters allowed after a `lang:`/`builtin:` id prefix. Real section ids
/// contain hyphens (`lang:Error-Handling`), so the remainder is broader than a
/// Zig identifier but still constrained to id-like bytes.
fn isPrefixedId(text: []const u8, prefix: []const u8) bool {
    if (!std.mem.startsWith(u8, text, prefix)) return false;
    const rest = text[prefix.len..];
    if (rest.len == 0) return false;
    for (rest) |c| {
        if (!(isIdentRest(c) or c == '-' or c == '.' or c == ':')) return false;
    }
    return true;
}

/// Zig keywords and primitive types treated as code-shape markers. Deliberately
/// excludes English-ambiguous words (`for`, `if`, `while`, `type`, `error`) so
/// prose queries stay natural language.
const code_words = [_][]const u8{
    "orelse",      "defer",          "errdefer",    "fn",          "pub",      "usize",
    "isize",       "u8",             "u16",         "u32",         "u64",      "u128",
    "i8",          "i16",            "i32",         "i64",         "i128",     "f16",
    "f32",         "f64",            "f80",         "f128",        "bool",     "void",
    "comptime",    "usingnamespace", "noinline",    "linksection", "callconv", "allowzero",
    "volatile",    "packed",         "extern",      "export",      "union",    "struct",
    "enum",        "switch",         "unreachable", "anytype",     "anyerror", "nosuspend",
    "threadlocal", "asm",            "var",         "const",       "mut",      "noreturn",
    "undefined",   "null",           "true",        "false",
};

/// Punctuation shapes that mark Zig syntax rather than prose. Two-character
/// operators survive `index.tokenize` (`->`, `==`, `?*`), while `[]` and
/// `!void` are only recognizable from the raw text.
const code_markers = [_][]const u8{
    "[]", "!void", "!*", "?*", "->", "==", "!=", "<=", ">=", "||", "&&", "=>", "::", "...",
};

fn isCodeWord(word: []const u8) bool {
    for (code_words) |candidate| {
        if (std.mem.eql(u8, word, candidate)) return true;
    }
    return false;
}

/// Scans identifier/alphanumeric runs in `raw` and reports whether any is a
/// Zig keyword or primitive type. Numeric types like `u8` stay whole runs.
fn hasCodeWord(raw: []const u8) bool {
    var i: usize = 0;
    while (i < raw.len) {
        if (!(std.ascii.isAlphanumeric(raw[i]) or raw[i] == '_')) {
            i += 1;
            continue;
        }
        const start = i;
        while (i < raw.len and (std.ascii.isAlphanumeric(raw[i]) or raw[i] == '_')) i += 1;
        if (isCodeWord(raw[start..i])) return true;
    }
    return false;
}

fn isCodeShape(raw: []const u8) bool {
    for (code_markers) |marker| {
        if (std.mem.indexOf(u8, raw, marker) != null) return true;
    }
    return hasCodeWord(raw);
}

/// Canonical target shape, decided from syntax alone: no whitespace and either
/// a Zig identifier, a dotted path, or a `lang:`/`builtin:` prefixed id. A
/// single Zig keyword/type (`u8`, `usize`, `fn`) is code, not canonical.
fn isCanonicalShape(raw: []const u8) bool {
    if (raw.len == 0) return false;
    for (raw) |c| {
        if (isSpace(c)) return false;
    }
    if (raw[0] == '@') return false;
    if (std.mem.startsWith(u8, raw, "grammar:")) return false;
    if (std.mem.indexOf(u8, raw, "<-") != null) return false;
    if (isPrefixedId(raw, "lang:") or isPrefixedId(raw, "builtin:")) return true;
    if (!isIdentifier(raw) and !isDottedPath(raw)) return false;
    // A bare keyword/type is a code shape, not an identifier target.
    if (isIdentifier(raw) and isCodeWord(raw)) return false;
    return true;
}

/// Classification follows the plan's route order. Grammar and builtin shapes
/// are predicates that a canonical target shape explicitly excludes, so
/// `grammar:Expr` and `@intCast` classify as grammar/builtin as required.
fn classify(raw: []const u8) QueryClass {
    if (std.mem.startsWith(u8, raw, "grammar:") or std.mem.indexOf(u8, raw, "<-") != null) {
        return .grammar;
    }
    if (raw.len > 0 and raw[0] == '@') return .builtin;
    if (isCanonicalShape(raw)) return .canonical;
    if (isCodeShape(raw)) return .code;
    return .natural_language;
}

/// Inner text of the first complete `"..."` phrase in `raw`, or null when no
/// closing quote follows the opening one. The returned slice is owned.
fn firstQuoted(allocator: std.mem.Allocator, raw: []const u8) !?[]const u8 {
    const open = std.mem.indexOfScalar(u8, raw, '"') orelse return null;
    const close = std.mem.indexOfScalarPos(u8, raw, open + 1, '"') orelse return null;
    return try allocator.dupe(u8, raw[open + 1 .. close]);
}

pub fn parse(allocator: std.mem.Allocator, raw: []const u8) !ParsedQuery {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n\x0b\x0c");
    const owned = try allocator.dupe(u8, trimmed);
    errdefer allocator.free(owned);

    // `index.tokenize` emits the exact-case token followed by its lowercase
    // subtokens. Terms are lowercase by contract, so exact-case tokens are
    // skipped; their lowercase forms are already emitted (`ArrayList` ->
    // `arraylist`, `array`, `list`). No stemming and no cross-word dedup.
    const tokens = try index.tokenize(allocator, trimmed);
    defer index.deinitTokens(allocator, tokens);
    var terms: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (terms.items) |term| allocator.free(term);
        terms.deinit(allocator);
    }
    for (tokens) |token| {
        if (hasUpper(token.text)) continue;
        const term = try allocator.dupe(u8, token.text);
        terms.append(allocator, term) catch |err| {
            allocator.free(term);
            return err;
        };
    }
    const term_slice = try terms.toOwnedSlice(allocator);
    errdefer {
        for (term_slice) |term| allocator.free(term);
        allocator.free(term_slice);
    }

    const quoted = try firstQuoted(allocator, trimmed);
    errdefer if (quoted) |text| allocator.free(text);

    return .{
        .raw = owned,
        .terms = term_slice,
        .quoted = quoted,
        .class = classify(trimmed),
    };
}

pub fn deinit(allocator: std.mem.Allocator, q: *ParsedQuery) void {
    allocator.free(q.raw);
    if (q.quoted) |quoted| allocator.free(quoted);
    for (q.terms) |term| allocator.free(term);
    allocator.free(q.terms);
}

pub fn passesFilter(node: *const graph.Node, filter: Filter) bool {
    if (filter.kinds.len != 0) {
        if (std.mem.indexOfScalar(graph.NodeKind, filter.kinds, node.kind) == null) return false;
    }
    // Module semantics reuse Phase 1's node id field: a plain, case-sensitive
    // prefix of `node.id`. `qualified_name` is deliberately not consulted, so
    // `std.` means the canonical id namespace and never an alias.
    if (filter.module_prefix) |prefix| {
        if (!std.mem.startsWith(u8, node.id, prefix)) return false;
    }
    return true;
}

fn hasTerm(q: ParsedQuery, needle: []const u8) bool {
    for (q.terms) |term| {
        if (std.mem.eql(u8, term, needle)) return true;
    }
    return false;
}

test "search_query parse trims and owns raw" {
    var q = try parse(std.testing.allocator, "  read a file \n");
    defer deinit(std.testing.allocator, &q);
    try std.testing.expectEqualStrings("read a file", q.raw);
    try std.testing.expectEqual(QueryClass.natural_language, q.class);
    try std.testing.expectEqual(@as(?[]const u8, null), q.quoted);
}

test "search_query classifies canonical identifiers and titles" {
    const cases = [_][]const u8{ "std.ArrayList", "Optionals", "lang:Optionals", "lang:Error-Handling" };
    for (cases) |case| {
        var q = try parse(std.testing.allocator, case);
        defer deinit(std.testing.allocator, &q);
        try std.testing.expectEqual(QueryClass.canonical, q.class);
    }
}

test "search_query classifies grammar productions" {
    const cases = [_][]const u8{ "grammar:Expr", "A <- B" };
    for (cases) |case| {
        var q = try parse(std.testing.allocator, case);
        defer deinit(std.testing.allocator, &q);
        try std.testing.expectEqual(QueryClass.grammar, q.class);
    }
}

test "search_query classifies builtins" {
    var q = try parse(std.testing.allocator, "@intCast");
    defer deinit(std.testing.allocator, &q);
    try std.testing.expectEqual(QueryClass.builtin, q.class);
}

test "search_query classifies code shapes" {
    const cases = [_][]const u8{ "[]const u8", "!void", "?*T", "orelse", "defer", "pub fn main", "usize", "u8" };
    for (cases) |case| {
        var q = try parse(std.testing.allocator, case);
        defer deinit(std.testing.allocator, &q);
        try std.testing.expectEqual(QueryClass.code, q.class);
    }
}

test "search_query classifies natural language" {
    var q = try parse(std.testing.allocator, "read a file");
    defer deinit(std.testing.allocator, &q);
    try std.testing.expectEqual(QueryClass.natural_language, q.class);
}

test "search_query extracts first quoted phrase" {
    var q = try parse(std.testing.allocator, "find \"ArrayList append\" please");
    defer deinit(std.testing.allocator, &q);
    try std.testing.expectEqualStrings("ArrayList append", q.quoted.?);

    var multiple = try parse(std.testing.allocator, "\"a\" and \"b\"");
    defer deinit(std.testing.allocator, &multiple);
    try std.testing.expectEqualStrings("a", multiple.quoted.?);

    var empty = try parse(std.testing.allocator, "\"\"");
    defer deinit(std.testing.allocator, &empty);
    try std.testing.expectEqualStrings("", empty.quoted.?);

    var unclosed = try parse(std.testing.allocator, "\"open");
    defer deinit(std.testing.allocator, &unclosed);
    try std.testing.expectEqual(@as(?[]const u8, null), unclosed.quoted);
}

test "search_query keeps ArrayList subtokens without stemming" {
    var q = try parse(std.testing.allocator, "ArrayList");
    defer deinit(std.testing.allocator, &q);
    try std.testing.expectEqual(@as(usize, 3), q.terms.len);
    try std.testing.expectEqualStrings("arraylist", q.terms[0]);
    try std.testing.expectEqualStrings("array", q.terms[1]);
    try std.testing.expectEqualStrings("list", q.terms[2]);
    try std.testing.expect(!hasTerm(q, "array-list"));
    try std.testing.expect(!hasTerm(q, "arra"));
}

test "search_query preserves order and duplicates" {
    var q = try parse(std.testing.allocator, "widget widget");
    defer deinit(std.testing.allocator, &q);
    try std.testing.expectEqual(@as(usize, 2), q.terms.len);
    try std.testing.expectEqualStrings("widget", q.terms[0]);
    try std.testing.expectEqualStrings("widget", q.terms[1]);
}

test "search_query drops stopwords but keeps code operators" {
    var natural = try parse(std.testing.allocator, "read a file");
    defer deinit(std.testing.allocator, &natural);
    try std.testing.expectEqual(@as(usize, 2), natural.terms.len);
    try std.testing.expectEqualStrings("read", natural.terms[0]);
    try std.testing.expectEqualStrings("file", natural.terms[1]);

    var code = try parse(std.testing.allocator, "?*T");
    defer deinit(std.testing.allocator, &code);
    try std.testing.expect(hasTerm(code, "?*"));
    try std.testing.expect(hasTerm(code, "t"));

    var arrow = try parse(std.testing.allocator, "A -> B");
    defer deinit(std.testing.allocator, &arrow);
    try std.testing.expect(hasTerm(arrow, "->"));
}

test "search_query empty query stays natural" {
    var q = try parse(std.testing.allocator, "   ");
    defer deinit(std.testing.allocator, &q);
    try std.testing.expectEqualStrings("", q.raw);
    try std.testing.expectEqual(@as(usize, 0), q.terms.len);
    try std.testing.expectEqual(QueryClass.natural_language, q.class);
}

test "search_query options defaults" {
    const opts: SearchOptions = .{};
    try std.testing.expectEqual(@as(u32, 10), opts.limit);
    try std.testing.expectEqual(Mode.auto, opts.mode);
    try std.testing.expectEqual(@as(usize, 0), opts.filter.kinds.len);
    try std.testing.expectEqual(@as(?[]const u8, null), opts.filter.module_prefix);
    try std.testing.expect(!opts.expand);
}

test "search_query passesFilter by kind" {
    const symbol: graph.Node = .{ .id = "std.ArrayList", .kind = .symbol, .title = "ArrayList" };
    const section: graph.Node = .{ .id = "lang:Optionals", .kind = .section, .title = "Optionals" };
    try std.testing.expect(passesFilter(&symbol, .{}));
    try std.testing.expect(passesFilter(&symbol, .{ .kinds = &.{.symbol} }));
    try std.testing.expect(!passesFilter(&symbol, .{ .kinds = &.{.section} }));
    try std.testing.expect(passesFilter(&section, .{ .kinds = &.{ .symbol, .section } }));
}

test "search_query passesFilter by module prefix on id" {
    const symbol: graph.Node = .{
        .id = "std.ArrayList",
        .kind = .symbol,
        .title = "ArrayList",
        .qualified_name = "custom.ArrayList",
    };
    try std.testing.expect(passesFilter(&symbol, .{ .module_prefix = "std." }));
    try std.testing.expect(passesFilter(&symbol, .{ .module_prefix = "std.ArrayList" }));
    try std.testing.expect(!passesFilter(&symbol, .{ .module_prefix = "custom" }));
    try std.testing.expect(!passesFilter(&symbol, .{ .module_prefix = "STD" }));
    try std.testing.expect(passesFilter(&symbol, .{ .module_prefix = null }));
}
