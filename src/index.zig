//! BM25 tokenizer and postings index for zighow.
//!
//! The tokenizer is code-aware: it preserves exact identifiers (`std.ArrayList.append_all`,
//! `@intCast`, `0.17.1`) so exact signature and symbol search stays possible, and adds
//! lowercase subtokens (path segments, snake_case parts, camelCase fragments) so
//! prose-style queries still match. There is no stemming. A minimal stopword list
//! (`the`, `a`, `and`, ...) is dropped; Zig keywords such as `for` and `orelse` are
//! deliberately kept. Operators of two or more characters (`->`, `==`, `...`) are kept;
//! lone punctuation is dropped.
//!
//! Numeric literals stay single tokens: radix prefixes (`0xFF`), digit separators
//! (`1_000`), dots between digits (`0.17.1`), and float exponents (`1.5e-3`).
//! Identifier tails are never swallowed: `123abc` splits into `123` + `abc`, and a
//! digit run stops before a dot that is followed by a letter (`foo.1.bar`).
//!
//! Field mapping decisions (documented for later tasks):
//! - `title`, `qualified_name`, `alias`, `summary`, and `body` map directly to
//!   their fields.
//! - Example nodes store code in `body`, so an example's body indexes under `code`
//!   (weight 1.2).
//! - A node's `signature_text` indexes under `code` (weight 1.2) as well:
//!   signatures are code, and exact-signature search relies on the preserved
//!   exact tokens plus their byte spans (`Token.start`/`Token.end`), which a
//!   query phase can use to verify a contiguous phrase match.
//! - Nodes without an explicit `qualified_name` fall back to their canonical
//!   `id` under the `qualified_name` field, so every symbol stays findable by
//!   its full path.
//! - `source_url`, `source_path`, `source_line`, and `provenance` are metadata
//!   and are deliberately not indexed.
//!
//! Postings: one posting per `(node, term, field)`. `field_mask` carries
//! exactly that field's bit and `tf` counts the term's occurrences within
//! that field only, so BM25F scoring can normalize per field and apply the
//! field weights in the score. `field_lengths` stores the raw per-field token
//! counts for exactly that purpose; `doc_lengths` keeps the weighted total
//! (sum of `weight(field)` times each field's token count) and `avg_length`
//! its mean.
//!
//! Term frequency is counted per exact token string: the exact-case token
//! (`Widget`) and its lowercase subtoken (`widget`) are distinct terms and
//! their tf never merges. This is intentional — exact-case search and
//! lowercase search stay separable.
//!
//! Determinism: nodes are indexed in id order; within a node, records are
//! emitted per field in wire order with terms sorted lexicographically; the
//! final `terms` slice is sorted lexicographically and each term's postings
//! are ordered by node id, with same-node postings following the Field wire
//! order. Identical graphs always produce identical indexes.

const std = @import("std");
const graph = @import("graph.zig");

/// The indexed text field of a node. Bit order is the wire contract for
/// `Posting.field_mask` and must not be reordered.
pub const Field = enum(u8) {
    title,
    qualified_name,
    alias,
    summary,
    body,
    code,
};

/// BM25 field weight for `field`: title 3.0, qualified_name 2.5, alias 2.0,
/// summary 1.5, body 1.0, code 1.2.
pub fn weight(field: Field) f32 {
    return switch (field) {
        .title => 3.0,
        .qualified_name => 2.5,
        .alias => 2.0,
        .summary => 1.5,
        .body => 1.0,
        .code => 1.2,
    };
}

/// The single bit for `field` inside `Posting.field_mask`, indexed by the
/// field's wire-contract position.
pub fn fieldBit(field: Field) u8 {
    const bits = [_]u8{ 1, 2, 4, 8, 16, 32 };
    return bits[@backingInt(field)];
}

/// One emitted token: its text and its exact byte span in the source text.
/// Subtokens carry the span of the fragment they were derived from, so a
/// query phase can verify contiguous phrase matches.
pub const Token = struct {
    text: []const u8,
    start: usize,
    end: usize,
};

/// Minimal stopword list. Deliberately excludes Zig keywords that carry
/// meaning in code (`for`, `orelse`, `comptime`, ...); `and`/`or` are kept as
/// English stopwords even though `and` is also a Zig operator keyword.
const stopwords = [_][]const u8{
    "a",    "an",   "and", "are", "as",   "at",   "be", "by",
    "from", "in",   "is",  "it",  "of",   "on",   "or", "that",
    "the",  "this", "to",  "was", "were", "with",
};

fn isStopword(text: []const u8) bool {
    for (stopwords) |word| {
        if (std.mem.eql(u8, text, word)) return true;
    }
    return false;
}

fn isSpace(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 11 or c == 12;
}

fn isAlpha(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z');
}

fn isUpper(c: u8) bool {
    return c >= 'A' and c <= 'Z';
}

fn isLower(c: u8) bool {
    return c >= 'a' and c <= 'z';
}

fn isDigit(c: u8) bool {
    return c >= '0' and c <= '9';
}

fn isRadixDigit(c: u8, radix: u8) bool {
    return switch (radix) {
        16 => isDigit(c) or (c >= 'a' and c <= 'f') or (c >= 'A' and c <= 'F'),
        2 => c == '0' or c == '1',
        8 => c >= '0' and c <= '7',
        else => false,
    };
}

fn isAlphaNum(c: u8) bool {
    return isAlpha(c) or isDigit(c);
}

/// Operator characters. A maximal run is kept only when at least two
/// characters long, which keeps `->`, `==`, and `...` while dropping lone
/// `.` or `;`.
fn isOpChar(c: u8) bool {
    return switch (c) {
        '+', '-', '*', '/', '%', '<', '>', '=', '!', '&', '|', '^', '~', '?', ':', '.' => true,
        else => false,
    };
}

fn lowerAscii(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    const buf = try allocator.alloc(u8, text.len);
    for (text, 0..) |c, i| {
        buf[i] = if (isUpper(c)) c + 32 else c;
    }
    return buf;
}

/// Appends a copy of `text` to `tokens` unless the identical text was already
/// emitted by the current word. Dedup is scoped to the word: `window` is the
/// index in `tokens` where the current word's emissions start. Stopword
/// filtering happens in the callers, which pass already-lowercased text.
fn appendToken(
    allocator: std.mem.Allocator,
    tokens: *std.ArrayList(Token),
    window: usize,
    text: []const u8,
    start: usize,
    end: usize,
) !void {
    if (text.len == 0) return;
    for (tokens.items[window..]) |existing| {
        if (std.mem.eql(u8, existing.text, text)) return;
    }
    const owned = try allocator.dupe(u8, text);
    errdefer allocator.free(owned);
    try tokens.append(allocator, .{ .text = owned, .start = start, .end = end });
}

/// Emits the lowercased `text` (span `text_start..text_start + text.len`)
/// unless it is a stopword.
fn emitLowered(
    allocator: std.mem.Allocator,
    tokens: *std.ArrayList(Token),
    window: usize,
    text: []const u8,
    text_start: usize,
) !void {
    const lowered = try lowerAscii(allocator, text);
    defer allocator.free(lowered);
    if (isStopword(lowered)) return;
    try appendToken(allocator, tokens, window, lowered, text_start, text_start + text.len);
}

/// Splits one camelCase identifier into lowercase fragments (`ArrayList` ->
/// `array`, `list`; `HTTPServer` -> `http`, `server`) and emits each.
fn emitCamelFragments(
    allocator: std.mem.Allocator,
    tokens: *std.ArrayList(Token),
    window: usize,
    part: []const u8,
    part_start: usize,
) !void {
    var frag_start: usize = 0;
    var k: usize = 1;
    while (k <= part.len) : (k += 1) {
        const boundary = k < part.len and isUpper(part[k]) and
            (isLower(part[k - 1]) or
                isDigit(part[k - 1]) or
                (isUpper(part[k - 1]) and k + 1 < part.len and isLower(part[k + 1])));
        if (boundary) {
            try emitLowered(allocator, tokens, window, part[frag_start..k], part_start + frag_start);
            frag_start = k;
        }
    }
    if (frag_start < part.len) {
        try emitLowered(allocator, tokens, window, part[frag_start..part.len], part_start + frag_start);
    }
}

/// Splits one path segment on `_` into snake parts and camel-splits each
/// part; also emits the lowercased whole segment.
fn emitSegment(
    allocator: std.mem.Allocator,
    tokens: *std.ArrayList(Token),
    window: usize,
    segment: []const u8,
    segment_start: usize,
) !void {
    try emitLowered(allocator, tokens, window, segment, segment_start);
    var part_start: usize = 0;
    var j: usize = 0;
    while (j <= segment.len) : (j += 1) {
        if (j == segment.len or segment[j] == '_') {
            if (j > part_start) {
                try emitCamelFragments(allocator, tokens, window, segment[part_start..j], segment_start + part_start);
            }
            part_start = j + 1;
        }
    }
}

/// Emits the exact word plus all lowercase subtokens for `text[start..end]`.
/// Subtoken generation: strip a leading `@` (builtin), split on `.` into path
/// segments, split each segment on `_` into snake parts, and camel-split each
/// part. Every generated string is deduplicated within the word. Generation
/// order is deterministic.
fn emitWord(
    allocator: std.mem.Allocator,
    tokens: *std.ArrayList(Token),
    text: []const u8,
    start: usize,
    end: usize,
) !void {
    // Everything emitted from here on belongs to this word; dedup compares
    // only against this window.
    const window = tokens.items.len;

    const raw = text[start..end];
    // Drop stopword words entirely, checked in lowercase so `The` goes too.
    const lowered_raw = try lowerAscii(allocator, raw);
    defer allocator.free(lowered_raw);
    if (isStopword(lowered_raw)) return;

    try appendToken(allocator, tokens, window, raw, start, end);

    // Strip a leading `@` (builtins) and run the pipeline on the bare name.
    var name = raw;
    var name_start = start;
    if (raw[0] == '@') {
        name = raw[1..];
        name_start = start + 1;
        try emitLowered(allocator, tokens, window, name, name_start);
    }

    // Split on `.` into path segments.
    var seg_start: usize = 0;
    var i: usize = 0;
    while (i <= name.len) : (i += 1) {
        if (i == name.len or name[i] == '.') {
            if (i > seg_start) {
                try emitSegment(allocator, tokens, window, name[seg_start..i], name_start + seg_start);
            }
            seg_start = i + 1;
        }
    }
}

/// Tokenizes `text` into code-aware tokens. The returned slice and every
/// token's text are owned by `allocator`; free them with `deinitTokens`.
/// Generation order is deterministic: for each word, the exact token comes
/// first, then subtokens left to right.
pub fn tokenize(allocator: std.mem.Allocator, text: []const u8) ![]Token {
    var tokens: std.ArrayList(Token) = .empty;
    errdefer {
        for (tokens.items) |t| allocator.free(t.text);
        tokens.deinit(allocator);
    }

    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (isSpace(c)) {
            i += 1;
            continue;
        }
        if (isAlpha(c) or c == '_' or c == '@') {
            var end = i + 1;
            while (end < text.len) {
                const d = text[end];
                if (isAlphaNum(d) or d == '_') {
                    end += 1;
                    continue;
                }
                // A dot belongs to the word only when an identifier character
                // follows, so `end.` and `foo.1` never swallow punctuation.
                if (d == '.' and end + 1 < text.len and isAlpha(text[end + 1])) {
                    end += 1;
                    continue;
                }
                break;
            }
            try emitWord(allocator, &tokens, text, i, end);
            i = end;
            continue;
        }
        if (isDigit(c)) {
            var end = i + 1;
            // Radix-prefixed literals (0x.., 0b.., 0o..) keep their digits.
            const radix: u8 = if (end < text.len and text[end] == 'x')
                16
            else if (end < text.len and text[end] == 'b')
                2
            else if (end < text.len and text[end] == 'o')
                8
            else
                0;
            if (radix != 0 and end + 1 < text.len and isRadixDigit(text[end + 1], radix)) {
                end += 2;
                while (end < text.len and isRadixDigit(text[end], radix)) end += 1;
            } else {
                // Decimal run: digits, digit separators, dots only between
                // digits, and a trailing float exponent — so `123abc` splits
                // into `123` + `abc` and `1.bar` never swallows the letters.
                while (end < text.len) {
                    const d = text[end];
                    if (isDigit(d)) {
                        end += 1;
                        continue;
                    }
                    if ((d == '.' or d == '_') and end + 1 < text.len and isDigit(text[end + 1])) {
                        end += 1;
                        continue;
                    }
                    break;
                }
                if (end < text.len and (text[end] == 'e' or text[end] == 'E')) {
                    var e = end + 1;
                    if (e < text.len and (text[e] == '+' or text[e] == '-')) e += 1;
                    if (e < text.len and isDigit(text[e])) {
                        while (e < text.len and isDigit(text[e])) e += 1;
                        end = e;
                    }
                }
            }
            const owned = try allocator.dupe(u8, text[i..end]);
            tokens.append(allocator, .{ .text = owned, .start = i, .end = end }) catch |err| {
                allocator.free(owned);
                return err;
            };
            i = end;
            continue;
        }
        if (isOpChar(c)) {
            var end = i + 1;
            while (end < text.len and isOpChar(text[end])) end += 1;
            if (end - i >= 2) {
                const owned = try allocator.dupe(u8, text[i..end]);
                tokens.append(allocator, .{ .text = owned, .start = i, .end = end }) catch |err| {
                    allocator.free(owned);
                    return err;
                };
            }
            i = end;
            continue;
        }
        i += 1;
    }
    return tokens.toOwnedSlice(allocator);
}

/// Frees a slice returned by `tokenize`.
pub fn deinitTokens(allocator: std.mem.Allocator, tokens: []Token) void {
    for (tokens) |t| allocator.free(t.text);
    allocator.free(tokens);
}

/// Raw per-field token counts for one node, indexed by the `Field` wire
/// position (`@intFromEnum`). Unweighted, so BM25F scoring can normalize each
/// field with its own length and apply the field weight in the score.
pub const FieldLengths = [6]f32;

/// One aggregated occurrence of a term in one field of one node; `text` is
/// owned.
const Agg = struct {
    text: []const u8,
    tf: u32,
};

/// One term occurrence record destined for the postings lists: one per
/// `(node, term, field)`, with a single-bit `field_mask`. `term_id` indexes
/// the build-local unique-term table; the index itself owns the term strings.
const Record = struct {
    term_id: u32,
    node: u32,
    field_mask: u8,
    tf: u32,
};

/// One term with its postings, ordered by node id.
pub const TermPostings = struct {
    term: []const u8,
    postings: []Posting,
};

/// One inverted-index entry: the node, the fields the term occurred in, and
/// the total term frequency across those fields.
pub const Posting = struct {
    node: u32,
    field_mask: u8,
    tf: u32,
};

/// The BM25-ready index. `terms` is sorted lexicographically; each term's
/// postings are sorted by node id (same-node postings follow the Field wire
/// order). `doc_lengths` is the weighted total document length and
/// `field_lengths` the raw per-field token counts behind it. The caller owns
/// the `Index` and must free it with `deinit`, passing the same allocator
/// used for `build`.
pub const Index = struct {
    terms: []TermPostings,
    doc_lengths: []f32,
    field_lengths: []FieldLengths,
    doc_count: u32,
    avg_length: f32,

    pub fn deinit(self: *Index, allocator: std.mem.Allocator) void {
        for (self.terms) |tp| {
            allocator.free(tp.term);
            allocator.free(tp.postings);
        }
        allocator.free(self.terms);
        allocator.free(self.doc_lengths);
        allocator.free(self.field_lengths);
    }
};

fn aggLessThan(_: void, a: Agg, b: Agg) bool {
    return std.mem.order(u8, a.text, b.text) == .lt;
}

fn termLessThan(term_texts: []const []const u8, a: u32, b: u32) bool {
    return std.mem.order(u8, term_texts[a], term_texts[b]) == .lt;
}

/// Field iteration order for deterministic record emission (wire order).
const field_order = [_]Field{ .title, .qualified_name, .alias, .summary, .body, .code };

/// Indexes one field's text into its own per-field aggregation buckets.
fn indexNodeField(
    allocator: std.mem.Allocator,
    field_aggs: *[6]std.ArrayList(Agg),
    field_maps: *[6]std.StringHashMap(u32),
    field_counts: *[6]usize,
    text: []const u8,
    field: Field,
) !void {
    const f = @backingInt(field);
    field_counts[f] += try indexField(allocator, &field_aggs[f], &field_maps[f], text);
}

/// Tokenizes one field's text, aggregates per-term counts into
/// `aggs`/`map`, and returns the number of tokens seen.
fn indexField(
    allocator: std.mem.Allocator,
    aggs: *std.ArrayList(Agg),
    map: *std.StringHashMap(u32),
    text: []const u8,
) !usize {
    const tokens = try tokenize(allocator, text);
    defer deinitTokens(allocator, tokens);
    for (tokens) |t| {
        if (map.get(t.text)) |pos| {
            aggs.items[pos].tf += 1;
        } else {
            const owned = try allocator.dupe(u8, t.text);
            try aggs.append(allocator, .{ .text = owned, .tf = 1 });
            try map.put(owned, @intCast(aggs.items.len - 1));
        }
    }
    return tokens.len;
}

/// Builds the BM25 index for `g`. See the module comment for field mapping,
/// weighting, and determinism guarantees. The caller owns the returned
/// `Index` and must free it with `Index.deinit`.
pub fn build(allocator: std.mem.Allocator, g: *const graph.Graph) !Index {
    var records: std.ArrayList(Record) = .empty;
    errdefer records.deinit(allocator);
    const doc_lengths = try allocator.alloc(f32, g.nodes.items.len);
    errdefer allocator.free(doc_lengths);
    const field_lengths = try allocator.alloc(FieldLengths, g.nodes.items.len);
    errdefer allocator.free(field_lengths);

    var term_texts: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (term_texts.items) |s| allocator.free(s);
        term_texts.deinit(allocator);
    }
    var term_ids = std.StringHashMap(u32).init(allocator);
    defer term_ids.deinit();

    var total_length: f64 = 0;
    for (g.nodes.items, 0..) |node, idx| {
        // One aggregation bucket per field keeps per-field tf recoverable.
        var field_aggs: [6]std.ArrayList(Agg) = .{
            .empty, .empty, .empty, .empty, .empty, .empty,
        };
        errdefer {
            for (&field_aggs) |*list| {
                for (list.items) |agg| allocator.free(agg.text);
                list.deinit(allocator);
            }
        }
        var field_maps: [6]std.StringHashMap(u32) = undefined;
        for (&field_maps) |*map| map.* = std.StringHashMap(u32).init(allocator);
        defer {
            for (&field_maps) |*map| map.deinit();
        }
        var field_counts = [_]usize{ 0, 0, 0, 0, 0, 0 };

        try indexNodeField(allocator, &field_aggs, &field_maps, &field_counts, node.title, .title);
        const qname = node.qualified_name orelse node.id;
        try indexNodeField(allocator, &field_aggs, &field_maps, &field_counts, qname, .qualified_name);
        for (node.aliases) |alias| {
            try indexNodeField(allocator, &field_aggs, &field_maps, &field_counts, alias, .alias);
        }
        if (node.summary) |summary| {
            try indexNodeField(allocator, &field_aggs, &field_maps, &field_counts, summary, .summary);
        }
        if (node.body) |body| {
            const body_field: Field = if (node.kind == .example) .code else .body;
            try indexNodeField(allocator, &field_aggs, &field_maps, &field_counts, body, body_field);
        }
        if (node.signature_text) |signature| {
            try indexNodeField(allocator, &field_aggs, &field_maps, &field_counts, signature, .code);
        }

        var lens: FieldLengths = .{ 0, 0, 0, 0, 0, 0 };
        for (field_counts, 0..) |count, f| lens[f] = @floatFromInt(count);
        field_lengths[idx] = lens;
        var length: f32 = 0;
        for (lens, 0..) |len, f| length += len * weight(field_order[f]);
        doc_lengths[idx] = length;
        total_length += length;

        // Emit this node's records per field in wire order, terms sorted
        // lexicographically, so a term's postings come out node-sorted and
        // same-node postings follow a deterministic field order.
        for (field_order, 0..) |field, f| {
            const aggs = &field_aggs[f];
            std.mem.sort(Agg, aggs.items, {}, aggLessThan);
            for (aggs.items) |agg| {
                var term_id: u32 = undefined;
                if (term_ids.get(agg.text)) |existing| {
                    term_id = existing;
                } else {
                    const owned_term = try allocator.dupe(u8, agg.text);
                    term_texts.append(allocator, owned_term) catch |err| {
                        allocator.free(owned_term);
                        return err;
                    };
                    term_id = @intCast(term_texts.items.len - 1);
                    term_ids.put(owned_term, term_id) catch return error.OutOfMemory;
                }
                records.append(allocator, .{
                    .term_id = term_id,
                    .node = @intCast(idx),
                    .field_mask = fieldBit(field),
                    .tf = agg.tf,
                }) catch return error.OutOfMemory;
            }
        }
        for (&field_aggs) |*list| {
            for (list.items) |agg| allocator.free(agg.text);
            list.deinit(allocator);
        }
    }

    // Sort unique terms lexicographically and map first-seen ids to positions.
    const sorted_order = try allocator.alloc(u32, term_texts.items.len);
    errdefer allocator.free(sorted_order);
    for (sorted_order, 0..) |*slot, i| slot.* = @intCast(i);
    std.mem.sort(u32, sorted_order, term_texts.items, termLessThan);
    var postings_lists = try allocator.alloc(std.ArrayList(Posting), term_texts.items.len);
    errdefer {
        for (postings_lists) |*list| list.deinit(allocator);
        allocator.free(postings_lists);
    }
    for (postings_lists) |*list| list.* = .empty;

    // Records were appended in node order with per-node terms sorted, so
    // each term's postings come out node-sorted for free. Index by first-seen
    // term id; `sorted_order` maps those ids to output positions later.
    for (records.items) |r| {
        try postings_lists[r.term_id].append(allocator, .{
            .node = r.node,
            .field_mask = r.field_mask,
            .tf = r.tf,
        });
    }

    // Shrink each postings buffer to exactly its items so ownership can move
    // into `terms` without a capacity/length free mismatch; `toOwnedSlice`
    // empties the list, leaving `postings_lists` wrappers inert.
    var collected: std.ArrayList([]Posting) = .empty;
    errdefer {
        for (collected.items) |p| allocator.free(p);
        collected.deinit(allocator);
    }
    for (sorted_order) |old_id| {
        const postings = try postings_lists[old_id].toOwnedSlice(allocator);
        collected.append(allocator, postings) catch |err| {
            allocator.free(postings);
            return err;
        };
    }

    // No allocation happens below, so `terms` can never be left partial.
    const terms = try allocator.alloc(TermPostings, sorted_order.len);
    for (sorted_order, 0..) |old_id, position| {
        terms[position] = .{
            .term = term_texts.items[old_id],
            .postings = collected.items[position],
        };
    }
    // Ownership of the term strings and posting buffers moved into `terms`;
    // the record/term tables and posting wrappers no longer own anything, so
    // only their own backing slices are freed here.
    records.deinit(allocator);
    term_texts.deinit(allocator);
    collected.deinit(allocator);
    allocator.free(postings_lists);
    allocator.free(sorted_order);

    const avg_length: f32 = if (g.nodes.items.len == 0)
        0.0
    else
        @floatCast(total_length / @as(f64, @floatFromInt(g.nodes.items.len)));
    return .{
        .terms = terms,
        .doc_lengths = doc_lengths,
        .field_lengths = field_lengths,
        .doc_count = @intCast(g.nodes.items.len),
        .avg_length = avg_length,
    };
}

fn termsContain(terms: []const Token, needle: []const u8) bool {
    for (terms) |t| {
        if (std.mem.eql(u8, t.text, needle)) return true;
    }
    return false;
}

fn freeTokens(allocator: std.mem.Allocator, terms: []const Token) void {
    for (terms) |t| allocator.free(t.text);
    allocator.free(terms);
}

fn tokenSpan(terms: []const Token, needle: []const u8) ?Token {
    for (terms) |t| {
        if (std.mem.eql(u8, t.text, needle)) return t;
    }
    return null;
}

fn fixtureGraph(allocator: std.mem.Allocator) !graph.Graph {
    var g = graph.Graph.init(allocator);
    errdefer g.deinit();
    _ = try g.addNode(.{
        .id = "pkg.Widget",
        .kind = .symbol,
        .title = "Widget",
        .qualified_name = "pkg.Widget",
        .summary = "A widget summary.",
        .signature_text = "pub fn make()",
        .source_path = "pkg/widget.zig",
        .aliases = &.{"other.Widget"},
    });
    _ = try g.addNode(.{
        .id = "example:pkg.Widget.make:1",
        .kind = .example,
        .title = "example",
        .body = "const list = std.ArrayList(i32).init(allocator); list.append(item);",
        .source_path = "example.zig",
    });
    _ = try g.addNode(.{
        .id = "lang:C",
        .kind = .section,
        .title = "C",
        .body = "Prose body text.",
        .source_path = "lang/c.zig",
    });
    return g;
}

test "splits code identifiers and keeps the whole token" {
    const terms = try tokenize(std.testing.allocator, "std.ArrayList.append_all @intCast");
    defer freeTokens(std.testing.allocator, terms);
    try std.testing.expect(termsContain(terms, "std.ArrayList.append_all"));
    try std.testing.expect(termsContain(terms, "arraylist"));
    try std.testing.expect(termsContain(terms, "append"));
    try std.testing.expect(termsContain(terms, "all"));
    try std.testing.expect(termsContain(terms, "@intCast"));
}

test "does not stem Zig symbols" {
    const terms = try tokenize(std.testing.allocator, "allocating allocator allocation");
    defer freeTokens(std.testing.allocator, terms);
    try std.testing.expect(!termsContain(terms, "alloc"));
}

test "keeps multi-char operators and drops lone punctuation" {
    const terms = try tokenize(std.testing.allocator, "a -> b == c ... d");
    defer freeTokens(std.testing.allocator, terms);
    try std.testing.expect(termsContain(terms, "->"));
    try std.testing.expect(termsContain(terms, "=="));
    try std.testing.expect(termsContain(terms, "..."));
    try std.testing.expect(!termsContain(terms, "("));
    try std.testing.expect(!termsContain(terms, ";"));
}

test "lowers builtin names but keeps the @ token" {
    const terms = try tokenize(std.testing.allocator, "@intCast @TypeOf");
    defer freeTokens(std.testing.allocator, terms);
    try std.testing.expect(termsContain(terms, "@intCast"));
    try std.testing.expect(termsContain(terms, "intcast"));
    try std.testing.expect(termsContain(terms, "int"));
    try std.testing.expect(termsContain(terms, "cast"));
    try std.testing.expect(termsContain(terms, "@TypeOf"));
    try std.testing.expect(termsContain(terms, "typeof"));
}

test "splits camelCase and PascalCase identifiers" {
    const terms = try tokenize(std.testing.allocator, "maxLength HTTPServer");
    defer freeTokens(std.testing.allocator, terms);
    try std.testing.expect(termsContain(terms, "maxlength"));
    try std.testing.expect(termsContain(terms, "max"));
    try std.testing.expect(termsContain(terms, "length"));
    try std.testing.expect(termsContain(terms, "httpserver"));
    try std.testing.expect(termsContain(terms, "http"));
    try std.testing.expect(termsContain(terms, "server"));
}

test "drops minimal stopwords" {
    const terms = try tokenize(std.testing.allocator, "the allocator of it is a widget");
    defer freeTokens(std.testing.allocator, terms);
    try std.testing.expect(termsContain(terms, "allocator"));
    try std.testing.expect(termsContain(terms, "widget"));
    try std.testing.expect(!termsContain(terms, "the"));
    try std.testing.expect(!termsContain(terms, "of"));
    try std.testing.expect(!termsContain(terms, "it"));
    try std.testing.expect(!termsContain(terms, "is"));
    try std.testing.expect(!termsContain(terms, "a"));
}

test "reports exact byte spans" {
    const text = "let x = 5;";
    const terms = try tokenize(std.testing.allocator, text);
    defer freeTokens(std.testing.allocator, terms);
    const x = tokenSpan(terms, "x").?;
    try std.testing.expectEqual(@as(usize, 4), x.start);
    try std.testing.expectEqual(@as(usize, 5), x.end);
    const five = tokenSpan(terms, "5").?;
    try std.testing.expectEqual(@as(usize, 8), five.start);
    try std.testing.expectEqual(@as(usize, 9), five.end);
}

test "returns no tokens for empty or whitespace text" {
    const empty = try tokenize(std.testing.allocator, "");
    defer freeTokens(std.testing.allocator, empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    const ws = try tokenize(std.testing.allocator, "  \n\t ");
    defer freeTokens(std.testing.allocator, ws);
    try std.testing.expectEqual(@as(usize, 0), ws.len);
}

test "does not swallow a trailing dot into the token" {
    const terms = try tokenize(std.testing.allocator, "ArrayList.");
    defer freeTokens(std.testing.allocator, terms);
    try std.testing.expect(termsContain(terms, "ArrayList"));
    try std.testing.expect(!termsContain(terms, "."));
    try std.testing.expect(!termsContain(terms, "ArrayList."));
}

test "keeps numeric literals as single tokens" {
    const terms = try tokenize(std.testing.allocator, "0.17.1 0xFF 42 1_000 1.5e-3");
    defer freeTokens(std.testing.allocator, terms);
    try std.testing.expect(termsContain(terms, "0.17.1"));
    try std.testing.expect(termsContain(terms, "0xFF"));
    try std.testing.expect(termsContain(terms, "42"));
    try std.testing.expect(termsContain(terms, "1_000"));
    try std.testing.expect(termsContain(terms, "1.5e-3"));
}

test "does not swallow identifier tails into numeric tokens" {
    // `123abc` must split into the number and the word, and a digit run must
    // not swallow dots that are followed by letters (`foo.1.bar`).
    const terms = try tokenize(std.testing.allocator, "123abc foo.1.bar");
    defer freeTokens(std.testing.allocator, terms);
    try std.testing.expect(termsContain(terms, "123"));
    try std.testing.expect(termsContain(terms, "abc"));
    try std.testing.expect(termsContain(terms, "foo"));
    try std.testing.expect(termsContain(terms, "1"));
    try std.testing.expect(termsContain(terms, "bar"));
    try std.testing.expect(!termsContain(terms, "123abc"));
    try std.testing.expect(!termsContain(terms, "1.bar"));
}

fn findPosting(tp: TermPostings, node: u32, field_mask: u8) ?Posting {
    for (tp.postings) |p| {
        if (p.node == node and p.field_mask == field_mask) return p;
    }
    return null;
}

fn postingsEqual(postings: []const Posting, expected: []const Posting) !bool {
    if (postings.len != expected.len) return false;
    for (postings, expected) |actual, want| {
        if (actual.node != want.node or
            actual.field_mask != want.field_mask or
            actual.tf != want.tf) return false;
    }
    return true;
}

fn termsContainIn(index_terms: []const TermPostings, needle: []const u8) ?TermPostings {
    for (index_terms) |tp| {
        if (std.mem.eql(u8, tp.term, needle)) return tp;
    }
    return null;
}

test "build indexes fixture graph with weighted doc lengths" {
    var g = try fixtureGraph(std.testing.allocator);
    defer g.deinit();
    var idx = try build(std.testing.allocator, &g);
    defer idx.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 3), idx.doc_count);
    // Hand-computed per-field token counts, indexed by Field position
    // (title, qualified_name, alias, summary, body, code):
    // node 0 "pkg.Widget": title "Widget" = 2 tokens, qualified_name
    //   "pkg.Widget" = 3, alias "other.Widget" = 3, summary = 2, signature
    //   (code) = 3.
    // node 1 example: title "example" = 1, id fallback qname
    //   "example:pkg.Widget.make:1" = 6, body (code) = 14.
    // node 2 "lang:C": title "C" = 2, id fallback qname "lang:C" = 3,
    //   body = 4.
    const want_field_lengths = [_]FieldLengths{
        .{ 2, 3, 3, 2, 0, 3 },
        .{ 1, 6, 0, 0, 0, 14 },
        .{ 2, 3, 0, 0, 4, 0 },
    };
    for (idx.field_lengths, want_field_lengths) |got, want| {
        for (got, want) |g_len, w_len| try std.testing.expectEqual(w_len, g_len);
    }
    // Weighted totals (field weights: title 3.0, qualified_name 2.5, alias
    // 2.0, summary 1.5, body 1.0, code 1.2):
    // node 0: 3.0*2 + 2.5*3 + 2.0*3 + 1.5*2 + 1.2*3 = 26.1
    // node 1: 3.0*1 + 2.5*6 + 1.2*14 = 34.8
    // node 2: 3.0*2 + 2.5*3 + 1.0*4 = 17.5
    try std.testing.expectApproxEqAbs(@as(f32, 26.1), idx.doc_lengths[0], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 34.8), idx.doc_lengths[1], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, 17.5), idx.doc_lengths[2], 0.001);
    try std.testing.expectApproxEqAbs(@as(f32, (26.1 + 34.8 + 17.5) / 3.0), idx.avg_length, 0.001);
}

test "build sorts terms lexicographically and postings by node then field" {
    var g = try fixtureGraph(std.testing.allocator);
    defer g.deinit();
    var idx = try build(std.testing.allocator, &g);
    defer idx.deinit(std.testing.allocator);
    for (idx.terms[1..], idx.terms[0 .. idx.terms.len - 1]) |next, prev| {
        try std.testing.expect(std.mem.order(u8, prev.term, next.term) == .lt);
    }
    for (idx.terms) |tp| {
        for (tp.postings[1..], tp.postings[0 .. tp.postings.len - 1]) |next, prev| {
            try std.testing.expect(prev.node <= next.node);
            if (prev.node == next.node) {
                // Same node: postings follow the Field wire order.
                try std.testing.expect(prev.field_mask < next.field_mask);
            }
        }
    }
}

test "build emits one posting per node-term-field" {
    var g = try fixtureGraph(std.testing.allocator);
    defer g.deinit();
    var idx = try build(std.testing.allocator, &g);
    defer idx.deinit(std.testing.allocator);
    // "widget" appears in node 0's title, qualified_name, alias, and summary,
    // and in node 1's id-fallback qualified name: five postings, one bit each.
    const widget = termsContainIn(idx.terms, "widget").?;
    try std.testing.expect(try postingsEqual(widget.postings, &[5]Posting{
        .{ .node = 0, .field_mask = 1, .tf = 1 }, // title
        .{ .node = 0, .field_mask = 2, .tf = 1 }, // qualified_name
        .{ .node = 0, .field_mask = 4, .tf = 1 }, // alias
        .{ .node = 0, .field_mask = 8, .tf = 1 }, // summary
        .{ .node = 1, .field_mask = 2, .tf = 1 }, // qualified_name (id fallback)
    }));
    // "pkg" appears once per node in the qualified-name field only.
    const pkg = termsContainIn(idx.terms, "pkg").?;
    try std.testing.expect(try postingsEqual(pkg.postings, &[2]Posting{
        .{ .node = 0, .field_mask = 2, .tf = 1 },
        .{ .node = 1, .field_mask = 2, .tf = 1 },
    }));
}

test "same term in two fields produces two distinct postings" {
    var g = try fixtureGraph(std.testing.allocator);
    defer g.deinit();
    var idx = try build(std.testing.allocator, &g);
    defer idx.deinit(std.testing.allocator);
    // "example" is node 1's title and also occurs in its id-fallback
    // qualified name: the same node yields two postings with different bits
    // and separate per-field tf.
    const example = termsContainIn(idx.terms, "example").?;
    try std.testing.expect(try postingsEqual(example.postings, &[2]Posting{
        .{ .node = 1, .field_mask = 1, .tf = 1 }, // title
        .{ .node = 1, .field_mask = 2, .tf = 1 }, // qualified_name
    }));
}

test "exact-case and lowercase tokens intentionally split tf" {
    var g = try fixtureGraph(std.testing.allocator);
    defer g.deinit();
    var idx = try build(std.testing.allocator, &g);
    defer idx.deinit(std.testing.allocator);
    // Node 0's title "Widget" emits the exact-case token "Widget" and the
    // lowercase subtoken "widget" as two distinct terms; tf never merges
    // across case.
    const exact = termsContainIn(idx.terms, "Widget").?;
    try std.testing.expect(try postingsEqual(exact.postings, &[1]Posting{
        .{ .node = 0, .field_mask = 1, .tf = 1 },
    }));
    const lowered = termsContainIn(idx.terms, "widget").?;
    // Four fields of node 0 plus node 1's id-fallback qualified name.
    try std.testing.expectEqual(@as(usize, 5), lowered.postings.len);
    const title_posting = findPosting(lowered, 0, 1).?;
    try std.testing.expectEqual(@as(u32, 1), title_posting.tf);
}

test "example bodies are indexed under the code field" {
    var g = try fixtureGraph(std.testing.allocator);
    defer g.deinit();
    var idx = try build(std.testing.allocator, &g);
    defer idx.deinit(std.testing.allocator);
    // "item" appears only in the example's body, which is code for examples.
    const item = termsContainIn(idx.terms, "item").?;
    try std.testing.expectEqual(@as(usize, 1), item.postings.len);
    try std.testing.expectEqual(@as(u32, 1), item.postings[0].node);
    try std.testing.expectEqual(@as(u8, 32), item.postings[0].field_mask);
    // A non-example body must NOT carry the code bit.
    const prose = termsContainIn(idx.terms, "prose").?;
    try std.testing.expectEqual(@as(u8, 16), prose.postings[0].field_mask);
}

test "signatures are indexed under the code field" {
    var g = try fixtureGraph(std.testing.allocator);
    defer g.deinit();
    var idx = try build(std.testing.allocator, &g);
    defer idx.deinit(std.testing.allocator);
    // "pub" appears only in the signature, which indexes under code.
    const pub_ = termsContainIn(idx.terms, "pub").?;
    try std.testing.expectEqual(@as(usize, 1), pub_.postings.len);
    try std.testing.expectEqual(@as(u32, 0), pub_.postings[0].node);
    try std.testing.expectEqual(@as(u8, 32), pub_.postings[0].field_mask);
}

test "canonical id falls back to the qualified name field" {
    var g = try fixtureGraph(std.testing.allocator);
    defer g.deinit();
    var idx = try build(std.testing.allocator, &g);
    defer idx.deinit(std.testing.allocator);
    // "lang" only appears in the canonical id "lang:C", which falls back to
    // the qualified-name field for nodes without an explicit qualified name.
    const lang = termsContainIn(idx.terms, "lang").?;
    try std.testing.expectEqual(@as(usize, 1), lang.postings.len);
    try std.testing.expectEqual(@as(u32, 2), lang.postings[0].node);
    try std.testing.expectEqual(@as(u8, 2), lang.postings[0].field_mask);
}

test "alias terms carry the alias field bit" {
    var g = try fixtureGraph(std.testing.allocator);
    defer g.deinit();
    var idx = try build(std.testing.allocator, &g);
    defer idx.deinit(std.testing.allocator);
    const other = termsContainIn(idx.terms, "other").?;
    try std.testing.expectEqual(@as(usize, 1), other.postings.len);
    try std.testing.expectEqual(@as(u32, 0), other.postings[0].node);
    try std.testing.expectEqual(@as(u8, 4), other.postings[0].field_mask);
}

test "build is deterministic across runs" {
    var g = try fixtureGraph(std.testing.allocator);
    defer g.deinit();
    var a = try build(std.testing.allocator, &g);
    defer a.deinit(std.testing.allocator);
    var b = try build(std.testing.allocator, &g);
    defer b.deinit(std.testing.allocator);
    try std.testing.expectEqual(a.doc_count, b.doc_count);
    try std.testing.expectEqual(a.avg_length, b.avg_length);
    try std.testing.expectEqual(a.doc_lengths.len, b.doc_lengths.len);
    for (a.doc_lengths, b.doc_lengths) |x, y| try std.testing.expectEqual(x, y);
    try std.testing.expectEqual(a.field_lengths.len, b.field_lengths.len);
    for (a.field_lengths, b.field_lengths) |x, y| {
        for (x, y) |x_len, y_len| try std.testing.expectEqual(x_len, y_len);
    }
    try std.testing.expectEqual(a.terms.len, b.terms.len);
    for (a.terms, b.terms) |ta, tb| {
        try std.testing.expectEqualStrings(ta.term, tb.term);
        try std.testing.expectEqual(ta.postings.len, tb.postings.len);
        for (ta.postings, tb.postings) |pa, pb| {
            try std.testing.expectEqual(pa.node, pb.node);
            try std.testing.expectEqual(pa.field_mask, pb.field_mask);
            try std.testing.expectEqual(pa.tf, pb.tf);
        }
    }
}

test "empty graph yields zero documents" {
    var g = graph.Graph.init(std.testing.allocator);
    defer g.deinit();
    var idx = try build(std.testing.allocator, &g);
    defer idx.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 0), idx.doc_count);
    try std.testing.expectEqual(@as(usize, 0), idx.doc_lengths.len);
    try std.testing.expectEqual(@as(usize, 0), idx.field_lengths.len);
    try std.testing.expectEqual(@as(usize, 0), idx.terms.len);
    try std.testing.expectEqual(@as(f32, 0.0), idx.avg_length);
}

test "build OOM propagates without leaking" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 1 });
    var g = try fixtureGraph(std.testing.allocator);
    defer g.deinit();
    try std.testing.expectError(error.OutOfMemory, build(failing.allocator(), &g));
}
