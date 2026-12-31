//! BM25F term scoring over the Phase 1 index.
//!
//! `scoreTerm` looks one exact lowercase term up in the sorted
//! `decoded.index.terms` table, derives the document frequency from that term's
//! postings, and accumulates one `TermScore` per node that carries a posting.
//! There is no stemming and no graph access: the only inputs are the decoded
//! index, the term, the caller's per-field average lengths, and the BM25F
//! parameters.
//!
//! Per posting (one `(node, term, field)` record with a single-bit mask):
//!
//! ```text
//! tf'(t,d)   = sum_f  w_f * tf(t,d,f) / (1 - b + b * len(d,f)/avg_len(f))
//! score(t,d) = idf(t) * tf'(t,d) / (k1 + tf'(t,d))
//! idf(t)     = ln(1 + (N - df(t) + 0.5) / (df(t) + 0.5))
//! ```
//!
//! `len(d,f)` is the raw per-field token count from
//! `index.field_lengths[node][field]`, never the weighted document length, so
//! each field is normalized against its own average. Fields whose average
//! length is zero carry no tokens at all and are skipped instead of dividing
//! by zero.
//!
//! Postings are ordered by node id (see `index.zig`), so one linear pass
//! aggregates a node's fields and emits results already sorted by node id. A
//! final sort of just the appended range keeps that guarantee even if a caller
//! hands over an index whose postings are not ordered. The caller owns `out`
//! and must free it; results are appended through `decoded.allocator` (this
//! `std.ArrayList` is unmanaged and carries no allocator of its own).

const std = @import("std");
const zhg = @import("zhg");
const index = zhg.index;

/// BM25F and boost parameters. `exact_boost` and `phrase_boost` are applied by
/// the query/assembly layer; this module only consumes `k1` and `b`.
pub const Params = struct {
    k1: f32 = 1.2,
    b: f32 = 0.75,
    exact_boost: f32 = 8.0,
    phrase_boost: f32 = 1.5,
};

/// Upper bound on the per-term idf used in scoring. With N = 72,810 the raw
/// formula reaches ~10.8 for a df of 1, so a single rare typo-like term can
/// outrank a node that matches two or three ordinary query terms. The cap keeps
/// rare-term specificity (anything with df below ~3,000 is still maximal) while
/// restoring coordination: no single term is worth more than an `e^4 ≈ 54.6`
/// inverse-frequency factor. `idf()` itself stays the plan's exact formula.
pub const max_idf: f32 = 4.0;

/// One scored `(term, node)` pair. `matched_fields` is the OR of the field bit
/// masks of every posting that contributed to the score.
pub const TermScore = struct {
    node: u32,
    score: f32,
    matched_fields: u8,
};

/// Inverse document frequency. Defined exactly as the plan's formula; a `df`
/// above `doc_count` is clamped so the logarithm stays real and finite, which
/// is defensive only because `df` counts distinct posting nodes and can never
/// exceed `N` for a real index.
pub fn idf(df: u32, doc_count: u32) f32 {
    const n: f32 = @floatFromInt(doc_count);
    const d: f32 = @floatFromInt(@min(df, doc_count));
    return @log(1.0 + (n - d + 0.5) / (d + 0.5));
}

/// Binary-searches the sorted term table for an exact term.
fn findTerm(terms: []const index.TermPostings, needle: []const u8) ?*const index.TermPostings {
    var lo: usize = 0;
    var hi: usize = terms.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, terms[mid].term, needle)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return &terms[mid],
        }
    }
    return null;
}

/// Number of distinct nodes with a posting for `term`; zero when the term is
/// absent from the index. The assembly layer uses this to decide which query
/// terms are *scorable*: a term without a posting (a typo, a numeric type the
/// index never saw) must not prevent a full-coverage node from earning the
/// coordination boost.
pub fn termDocFreq(decoded: *const zhg.Decoded, term: []const u8) u32 {
    const found = findTerm(decoded.index.terms, term) orelse return 0;
    return postingDocCount(found.postings);
}

/// The capped idf `scoreTerm` applies to `term`; zero when absent. The
/// assembly layer uses it to weight a title-token match by term rarity.
pub fn termIdf(decoded: *const zhg.Decoded, term: []const u8) f32 {
    const found = findTerm(decoded.index.terms, term) orelse return 0.0;
    return @min(idf(postingDocCount(found.postings), decoded.index.doc_count), max_idf);
}

/// Number of distinct nodes in a node-ordered postings list.
fn postingDocCount(postings: []const index.Posting) u32 {
    if (postings.len == 0) return 0;
    var df: u32 = 1;
    var previous = postings[0].node;
    for (postings[1..]) |p| {
        if (p.node != previous) {
            df += 1;
            previous = p.node;
        }
    }
    return df;
}

fn termScoreLessThan(_: void, a: TermScore, b: TermScore) bool {
    return a.node < b.node;
}

/// Appends one `TermScore` per node with a posting for `term`, ordered by node
/// id. Appends nothing when the term is absent. See the module comment for the
/// scoring formula and `out` ownership.
pub fn scoreTerm(
    decoded: *const zhg.Decoded,
    term: []const u8,
    avg_field_len: index.FieldLengths,
    params: Params,
    out: *std.ArrayList(TermScore),
) !void {
    const found = findTerm(decoded.index.terms, term) orelse return;
    const postings = found.postings;
    const df = postingDocCount(postings);
    const term_idf = @min(idf(df, decoded.index.doc_count), max_idf);
    const start = out.items.len;
    const gpa = decoded.allocator;

    // Postings are node-ordered, so consecutive postings for the same node
    // form one document. Consume exactly that run, then emit one TermScore.
    var i: usize = 0;
    while (i < postings.len) {
        const node = postings[i].node;
        var weighted_tf: f32 = 0;
        var matched_fields: u8 = 0;
        while (i < postings.len and postings[i].node == node) : (i += 1) {
            const posting = postings[i];
            matched_fields |= posting.field_mask;
            // A posting carries exactly one field bit (index wire contract).
            const field_index = @ctz(posting.field_mask);
            if (field_index >= avg_field_len.len) continue;
            if (node >= decoded.index.field_lengths.len) continue;
            const avg_len = avg_field_len[field_index];
            if (!(avg_len > 0.0)) continue;
            const field_len = decoded.index.field_lengths[node][field_index];
            const norm = 1.0 - params.b + params.b * field_len / avg_len;
            if (!(norm > 0.0)) continue;
            const field: index.Field = @fromBackingInt(@intCast(field_index));
            weighted_tf += index.weight(field) *
                @as(f32, @floatFromInt(posting.tf)) / norm;
        }
        const denominator = params.k1 + weighted_tf;
        var score: f32 = 0.0;
        if (denominator > 0.0) score = term_idf * weighted_tf / denominator;
        // Default parameters keep this finite; never emit a non-finite score
        // for a malformed index or caller-supplied parameters.
        if (!std.math.isFinite(score)) score = 0.0;
        try out.append(gpa, .{
            .node = node,
            .score = score,
            .matched_fields = matched_fields,
        });
    }

    // Keep the output ordering guarantee even for an unordered index; this is
    // stable in the common case because postings already arrive node-sorted.
    std.mem.sort(TermScore, out.items[start..], {}, termScoreLessThan);
}

// ---------------------------------------------------------------------------
// Tests. Every fixture hand-builds a graph and index so term frequencies and
// raw field lengths are fully controlled and the expected scores are
// hand-computed from the formula above.
// ---------------------------------------------------------------------------

const testing = std.testing;

fn buildDecoded(allocator: std.mem.Allocator, nodes: []const zhg.graph.Node) !zhg.Decoded {
    var g = zhg.graph.Graph.init(allocator);
    errdefer g.deinit();
    for (nodes) |node| _ = try g.addNode(node);
    const idx = try index.build(allocator, &g);
    return .{
        .allocator = allocator,
        .graph = g,
        .index = idx,
        .productions = &.{},
        .stats = .{
            .nodes = nodes.len,
            .edges = 0,
            .declarations = 0,
            .examples = 0,
            .exclusions = 0,
            .unresolved = 0,
        },
        .manifest = .{
            .version = &.{},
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

/// Mean raw per-field token count over `doc_count`, matching what the Engine
/// precomputes once in `init`. Computed in f64 and cast once, exactly like the
/// weighted average in `index.build`.
fn averageFieldLengths(idx: *const index.Index) index.FieldLengths {
    var sums = [_]f64{ 0, 0, 0, 0, 0, 0 };
    if (idx.doc_count > 0) {
        for (idx.field_lengths) |lens| {
            for (lens, 0..) |len, f| sums[f] += len;
        }
        const docs: f64 = @floatFromInt(idx.doc_count);
        for (&sums) |*sum| sum.* /= docs;
    }
    var avg: index.FieldLengths = .{ 0, 0, 0, 0, 0, 0 };
    for (&avg, sums) |*slot, sum| slot.* = @floatCast(sum);
    return avg;
}

fn scoreFor(scores: []const TermScore, node: u32) ?TermScore {
    for (scores) |s| {
        if (s.node == node) return s;
    }
    return null;
}

test "search_score idf rewards rarer terms" {
    // idf(1, 10) = ln(1 + 9.5/1.5) = ln(22/3); idf(5, 10) = ln(2).
    try testing.expectApproxEqAbs(@as(f32, @log(22.0 / 3.0)), idf(1, 10), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, @log(2.0)), idf(5, 10), 1e-6);
    try testing.expect(idf(1, 10) > idf(9, 10));
    try testing.expect(idf(9, 10) >= 0.0);
    // Defensive clamp keeps a df above N finite rather than NaN.
    try testing.expect(std.math.isFinite(idf(11, 10)));
    try testing.expect(std.math.isFinite(idf(0, 0)));
}

test "search_score rarer term outranks common term" {
    var decoded = try buildDecoded(testing.allocator, &.{
        .{ .id = "a", .kind = .section, .title = "rare" },
        .{ .id = "b", .kind = .section, .title = "common" },
        .{ .id = "c", .kind = .section, .title = "common" },
    });
    defer decoded.deinit();
    const avg = averageFieldLengths(&decoded.index);
    // N=3, every title has one token, so avg_len(title)=1 and the field
    // normalization is 1.0 for both terms: tf' = w_title * 1 = 3.0.
    // idf(rare, N=3) = ln(1 + 2.5/1.5); idf(common, N=3) = ln(1 + 1.5/2.5).
    // score = idf * 3.0 / (1.2 + 3.0).
    var rare: std.ArrayList(TermScore) = .empty;
    defer rare.deinit(testing.allocator);
    try scoreTerm(&decoded, "rare", avg, .{}, &rare);
    try testing.expectEqual(@as(usize, 1), rare.items.len);
    try testing.expectEqual(@as(u32, 0), rare.items[0].node);
    try testing.expectEqual(@as(u8, 1), rare.items[0].matched_fields); // title
    try testing.expectApproxEqAbs(@as(f32, 0.7005923), rare.items[0].score, 1e-6);

    var common: std.ArrayList(TermScore) = .empty;
    defer common.deinit(testing.allocator);
    try scoreTerm(&decoded, "common", avg, .{}, &common);
    try testing.expectEqual(@as(usize, 2), common.items.len);
    for (common.items) |s| {
        try testing.expectApproxEqAbs(@as(f32, 0.33571688), s.score, 1e-6);
    }
    try testing.expect(rare.items[0].score > common.items[0].score);
    // Postings are node-ordered, so results are too.
    try testing.expectEqual(@as(u32, 1), common.items[0].node);
    try testing.expectEqual(@as(u32, 2), common.items[1].node);
}

test "search_score title field outweighs body field" {
    // Both nodes have a one-token title/body and a zero-token other field, so
    // avg_len(title) == avg_len(body) == 0.5: fields differ only by weight.
    // The "." title is non-empty but tokenless (lone punctuation is dropped).
    var decoded = try buildDecoded(testing.allocator, &.{
        .{ .id = "a", .kind = .section, .title = "word" },
        .{ .id = "b", .kind = .section, .title = ".", .body = "word" },
    });
    defer decoded.deinit();
    const avg = averageFieldLengths(&decoded.index);
    // N=2, df=2 -> idf = ln(1 + 0.5/2.5) = ln(1.2).
    // norm = 0.25 + 0.75 * (1/0.5) = 1.75 for either field.
    // title: tf' = 3.0/1.75; body: tf' = 1.0/1.75.
    var scores: std.ArrayList(TermScore) = .empty;
    defer scores.deinit(testing.allocator);
    try scoreTerm(&decoded, "word", avg, .{}, &scores);
    try testing.expectEqual(@as(usize, 2), scores.items.len);
    const title = scoreFor(scores.items, 0).?;
    const body = scoreFor(scores.items, 1).?;
    try testing.expectApproxEqAbs(@as(f32, 0.10724797), title.score, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.058813405), body.score, 1e-6);
    try testing.expect(title.score > body.score);
    try testing.expectEqual(@as(u8, 1), title.matched_fields);
    try testing.expectEqual(@as(u8, 16), body.matched_fields);
}

test "search_score normalizes with raw field lengths" {
    // Same term, same tf=1, different raw body lengths (1 vs 3 tokens).
    var decoded = try buildDecoded(testing.allocator, &.{
        .{ .id = "a", .kind = .section, .title = ".", .body = "word" },
        .{ .id = "b", .kind = .section, .title = ".", .body = "word filler filler" },
    });
    defer decoded.deinit();
    try testing.expectEqual(@as(f32, 1.0), decoded.index.field_lengths[0][4]);
    try testing.expectEqual(@as(f32, 3.0), decoded.index.field_lengths[1][4]);
    const avg = averageFieldLengths(&decoded.index);
    // avg_len(body) = (1 + 3)/2 = 2; N=2, df=2 -> idf = ln(1.2).
    // node a: norm = 0.25 + 0.75*1/2 = 0.625, tf' = 1/0.625 = 1.6.
    // node b: norm = 0.25 + 0.75*3/2 = 1.375, tf' = 1/1.375.
    try testing.expectApproxEqAbs(@as(f32, 2.0), avg[4], 1e-7);
    var scores: std.ArrayList(TermScore) = .empty;
    defer scores.deinit(testing.allocator);
    try scoreTerm(&decoded, "word", avg, .{}, &scores);
    try testing.expectEqual(@as(usize, 2), scores.items.len);
    try testing.expectApproxEqAbs(@as(f32, 0.10418375), scores.items[0].score, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.06880059), scores.items[1].score, 1e-6);
    try testing.expect(scores.items[0].score > scores.items[1].score);
    try testing.expectEqual(@as(u8, 16), scores.items[0].matched_fields);
}

test "search_score ORs field masks and stays node ordered" {
    var decoded = try buildDecoded(testing.allocator, &.{
        .{ .id = "a", .kind = .section, .title = "word", .body = "word" },
        .{ .id = "b", .kind = .section, .title = "word" },
        .{ .id = "c", .kind = .section, .title = ".", .body = "word" },
    });
    defer decoded.deinit();
    const avg = averageFieldLengths(&decoded.index);
    // avg_len(title) = avg_len(body) = 2/3; all three nodes carry "word",
    // so df=3, N=3 -> idf = ln(1 + 0.5/3.5) = ln(8/7).
    // node a: tf' = 3/1.375 + 1/1.375; node b: 3/1.375; node c: 1/1.375.
    var scores: std.ArrayList(TermScore) = .empty;
    defer scores.deinit(testing.allocator);
    try scoreTerm(&decoded, "word", avg, .{}, &scores);
    try testing.expectEqual(@as(usize, 3), scores.items.len);
    try testing.expectEqual(@as(u32, 0), scores.items[0].node);
    try testing.expectEqual(@as(u32, 1), scores.items[1].node);
    try testing.expectEqual(@as(u32, 2), scores.items[2].node);
    try testing.expectEqual(@as(u8, 1 | 16), scores.items[0].matched_fields);
    try testing.expectEqual(@as(u8, 1), scores.items[1].matched_fields);
    try testing.expectEqual(@as(u8, 16), scores.items[2].matched_fields);
    try testing.expectApproxEqAbs(@as(f32, 0.09453554), scores.items[0].score, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.08614932), scores.items[1].score, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.05038922), scores.items[2].score, 1e-6);
    // Re-running produces the identical order and scores (deterministic).
    var again: std.ArrayList(TermScore) = .empty;
    defer again.deinit(testing.allocator);
    try scoreTerm(&decoded, "word", avg, .{}, &again);
    try testing.expectEqual(scores.items.len, again.items.len);
    for (scores.items, again.items) |a, b| {
        try testing.expectEqual(a.node, b.node);
        try testing.expectEqual(a.score, b.score);
        try testing.expectEqual(a.matched_fields, b.matched_fields);
    }
}

test "search_score absent term appends nothing and all scores stay finite" {
    var decoded = try buildDecoded(testing.allocator, &.{
        .{ .id = "a", .kind = .section, .title = "alpha", .summary = "shared", .body = "common shared" },
        .{ .id = "b", .kind = .symbol, .title = "beta", .summary = "shared", .signature_text = "pub fn beta()" },
        .{ .id = "c", .kind = .example, .title = "gamma", .body = "common alpha" },
    });
    defer decoded.deinit();
    const avg = averageFieldLengths(&decoded.index);

    var absent: std.ArrayList(TermScore) = .empty;
    defer absent.deinit(testing.allocator);
    try scoreTerm(&decoded, "definitelyabsent", avg, .{}, &absent);
    try testing.expectEqual(@as(usize, 0), absent.items.len);

    // Every indexed term must score finite and node-ordered.
    for (decoded.index.terms) |tp| {
        var scores: std.ArrayList(TermScore) = .empty;
        defer scores.deinit(testing.allocator);
        try scoreTerm(&decoded, tp.term, avg, .{}, &scores);
        try testing.expectEqual(@as(usize, 0) < scores.items.len, true);
        for (scores.items, 0..) |s, i| {
            try testing.expect(std.math.isFinite(s.score));
            if (i > 0) try testing.expect(scores.items[i - 1].node < s.node);
        }
    }

    // A caller passing all-zero averages must not divide by zero.
    const zero_avg: index.FieldLengths = .{ 0, 0, 0, 0, 0, 0 };
    var zeros: std.ArrayList(TermScore) = .empty;
    defer zeros.deinit(testing.allocator);
    try scoreTerm(&decoded, "shared", zero_avg, .{}, &zeros);
    try testing.expectEqual(@as(usize, 2), zeros.items.len);
    for (zeros.items) |s| {
        try testing.expectEqual(@as(f32, 0.0), s.score);
        try testing.expect(std.math.isFinite(s.score));
    }
}

test "search_score empty index appends nothing" {
    var decoded = try buildDecoded(testing.allocator, &.{});
    defer decoded.deinit();
    var scores: std.ArrayList(TermScore) = .empty;
    defer scores.deinit(testing.allocator);
    try scoreTerm(&decoded, "word", .{ 0, 0, 0, 0, 0, 0 }, .{}, &scores);
    try testing.expectEqual(@as(usize, 0), scores.items.len);
}
