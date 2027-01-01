//! Phase 2 search engine: artifact loading, exact identifier resolution, and
//! ranked result assembly (BM25F aggregation, routing/coverage priors, filters,
//! example-to-owner collapse, snippets, and optional one-hop expansion).

const std = @import("std");
const zhg = @import("zhg");
const graph = zhg.graph;
const index = zhg.index;
const query = @import("query.zig");
const score = @import("score.zig");
const explore = @import("explore.zig");

/// Every ranking, snippet, and expansion constant lives here. The frozen
/// contract in `.superpowers/sdd/2026-12-31-zighow-phase2/interfaces.md`
/// requires routing to add constant boosts only, never per-query special
/// cases, and never discard a BM25 match:
///
/// * `grammar_kind_boost` lifts `grammar` nodes for a grammar-class query.
/// * `builtin_node_boost` lifts nodes whose id starts with `builtin:` for a
///   builtin-class query (`@intCast`).
/// * `code_field_boost` lifts a code-class query's node when its `code` field
///   contributed a posting.
/// * `coverage_boost` rewards a node that matches every distinct query term
///   (coordination-level boost). It applies to all classes, is added once,
///   never discards a candidate, and is independent of word order, so it is
///   not a per-query special case.
/// * `section_prior`, `concept_prior`, `module_prior` are query-independent
///   document priors: curated langref sections, concept nodes, and module nodes
///   are the canonical answer surface, while the bulk of the index is internal
///   implementation symbols (`std.zig.*`, `std.os.*`). They are added to
///   `routing` for every class, so prose intent is not drowned out by deeper
///   implementation nodes that happen to repeat a term.
/// * `expand_*` bound the optional graph context so `--expand` appends a small,
///   deterministic tail without changing the ranked prefix.
const ranking = struct {
    const params = score.Params{};
    const grammar_kind_boost: f32 = 10.0;
    const builtin_node_boost: f32 = 12.0;
    const code_field_boost: f32 = 1.0;
    const coverage_boost: f32 = 4.0;
    const section_prior: f32 = 4.0;
    const concept_prior: f32 = 8.0;
    const module_prior: f32 = 5.0;
    const depth_shallow_prior: f32 = 3.0;
    const depth_mid_prior: f32 = 1.5;
    const depth_deep_penalty: f32 = 2.0;
    const title_token_boost: f32 = 2.0;
    const title_exact_boost: f32 = 0.25;
    const full_coverage_symbol_boost: f32 = 2.0;
    const quoted_title_penalty: f32 = 2.0;

    const prose_keyword_factor: f32 = 0.25;
    const expand_score_factor: f32 = 0.5;
    const expand_per_parent_cap: u32 = 4;
    const expand_total_cap: usize = 12;
    const min_limit: u32 = 1;
    const max_limit: u32 = 50;
    const snippet_bytes: usize = 240;
    const ellipsis = "…";
};

/// Control-flow keywords. In a prose query (`natural_language`/`code` class)
/// these are mostly grammar noise: "sleep for a millisecond" must not rank the
/// `lang:for` section on the token `for`. In `canonical`, `grammar`, and
/// `builtin` queries they are meaningful names, so the factor applies only to
/// the two prose classes. Matches are never dropped; a keyword term contributes
/// `prose_keyword_factor` of its BM25F score and coordination weight.
const prose_keywords = [_][]const u8{
    "for",   "while",  "if",  "else", "switch", "try",   "catch",
    "defer", "orelse", "and", "or",   "return", "break", "continue",
};

fn isProseKeyword(term: []const u8) bool {
    for (prose_keywords) |keyword| {
        if (std.mem.eql(u8, term, keyword)) return true;
    }
    return false;
}

/// Weight of one query term in aggregation and coordination. Control-flow
/// keywords are cheap only for prose classes; everywhere else they keep full
/// weight.
fn termWeight(class: query.QueryClass, term: []const u8) f32 {
    const prose = class == .natural_language or class == .code;
    if (prose and isProseKeyword(term)) return ranking.prose_keyword_factor;
    return 1.0;
}

/// One node's running total while scoring. Components are kept separately so
/// `--explain` can show where a score came from; `score()` is their sum.
/// `best_term_score` is the largest weighted single-term contribution, the
/// documented base of the phrase bonus. `matched_weight` sums the
/// class-adjusted weights of the distinct query terms this node matched and
/// drives the coverage boost; `example_*` are filled by the collapse pass.
const Candidate = struct {
    node: u32,
    bm25: f32 = 0.0,
    routing: f32 = 0.0,
    exact: f32 = 0.0,
    phrase: f32 = 0.0,
    coverage: f32 = 0.0,
    /// Added by example collapse: the owner's score is raised to the best
    /// collapsed example's score, and this is the difference applied.
    collapsed: f32 = 0.0,
    best_term_score: f32 = 0.0,
    matched_fields: u8 = 0,
    matched_weight: f32 = 0.0,
    example_count: u32 = 0,
    example_node: ?u32 = null,

    fn score(self: Candidate) f32 {
        return self.bm25 + self.routing + self.exact + self.phrase + self.coverage + self.collapsed;
    }
};

/// Node-keyed accumulator. Candidates keep first-seen order (query order, then
/// node-ordered postings); the hash map is used for lookup only, never for
/// output order, and the final list is sorted explicitly.
const Accumulator = struct {
    allocator: std.mem.Allocator,
    index_by_node: std.AutoHashMap(u32, usize),
    candidates: std.ArrayList(Candidate),

    fn init(allocator: std.mem.Allocator) Accumulator {
        return .{
            .allocator = allocator,
            .index_by_node = std.AutoHashMap(u32, usize).init(allocator),
            .candidates = .empty,
        };
    }

    fn deinit(self: *Accumulator) void {
        self.index_by_node.deinit();
        self.candidates.deinit(self.allocator);
    }

    fn ensure(self: *Accumulator, graph_node: u32) !void {
        const gop = try self.index_by_node.getOrPut(graph_node);
        if (gop.found_existing) return;
        gop.value_ptr.* = self.candidates.items.len;
        try self.candidates.append(self.allocator, .{ .node = graph_node });
    }

    fn addTermScore(
        self: *Accumulator,
        term_score: score.TermScore,
        multiplicity: u32,
        term_weight: f32,
    ) !void {
        try self.ensure(term_score.node);
        const candidate = &self.candidates.items[self.index_by_node.get(term_score.node).?];
        const contribution = term_score.score * @as(f32, @floatFromInt(multiplicity)) * term_weight;
        candidate.bm25 += contribution;
        candidate.matched_weight += term_weight;
        candidate.matched_fields |= term_score.matched_fields;
        candidate.best_term_score = @max(candidate.best_term_score, contribution);
    }
};

/// `(score desc, node id asc)`, the frozen ranking order.
fn candidateRankLessThan(_: void, a: Candidate, b: Candidate) bool {
    if (a.score() != b.score()) return a.score() > b.score();
    return a.node < b.node;
}

/// Constant, query-class routing boost. A missing match never removes a
/// candidate; the boost is merely additive.
fn classBoost(class: query.QueryClass, graph_node: *const graph.Node, matched_fields: u8) f32 {
    return switch (class) {
        .grammar => if (graph_node.kind == .grammar) ranking.grammar_kind_boost else 0.0,
        .builtin => if (std.mem.startsWith(u8, graph_node.id, "builtin:")) ranking.builtin_node_boost else 0.0,
        .code => if (matched_fields & index.fieldBit(.code) != 0) ranking.code_field_boost else 0.0,
        .canonical, .natural_language => 0.0,
    };
}

/// Title-token bonus for builtins: their title *is* the canonical name
/// (`@cmpxchgWeak`), so a title-token match is a name match. Applying this to
/// every kind would just re-reward internal symbols that repeat a term.
fn nameFamilyTitleBoost(
    allocator: std.mem.Allocator,
    graph_node: *const graph.Node,
    terms: []const []const u8,
) f32 {
    if (graph_node.kind != .builtin) return 0.0;
    const matches = titleTokenMatches(allocator, graph_node, terms);
    return ranking.title_token_boost * @as(f32, @floatFromInt(matches));
}

/// Query-independent document prior. Curated documentation and module nodes
/// answer prose intent better than the internal symbols that dominate the raw
/// index; the priors are additive and never discard a BM25 candidate.
/// Whole-title match bonus: a node whose own title *is* a query term is a
/// direct name match (`lang:Atomics` for "atomics"). Case-insensitive and
/// query-order independent. Kept small so a title that is a common English word
/// cannot outweigh a multi-term body match.
fn titleExactBoost(graph_node: *const graph.Node, terms: []const []const u8) f32 {
    for (terms) |term| {
        if (std.ascii.eqlIgnoreCase(graph_node.title, term)) return ranking.title_exact_boost;
    }
    return 0.0;
}

fn kindPrior(graph_node: *const graph.Node) f32 {
    return switch (graph_node.kind) {
        .section => ranking.section_prior,
        .concept => ranking.concept_prior,
        .module => ranking.module_prior,
        else => 0.0,
    };
}

/// Number of canonical id segments: `std.ArrayList` is 2, `lang:Optionals` is
/// 2, `std.Io.Dir.openFile` is 4.
fn idDepth(id: []const u8) usize {
    var depth: usize = 1;
    for (id) |c| {
        if (c == '.' or c == ':') depth += 1;
    }
    return depth;
}

/// Number of distinct query terms whose text equals a token of the node's own
/// title (after the Phase 1 camelCase/snake-case tokenizer). This is a title
/// token match, not a full-title match. Returns 0 on allocation failure rather
/// than dropping a candidate.
fn titleTokenMatches(
    allocator: std.mem.Allocator,
    graph_node: *const graph.Node,
    terms: []const []const u8,
) usize {
    const tokens = index.tokenize(allocator, graph_node.title) catch return 0;
    defer index.deinitTokens(allocator, tokens);
    var matches: usize = 0;
    for (terms) |term| {
        for (tokens) |token| {
            if (std.mem.eql(u8, token.text, term)) {
                matches += 1;
                break;
            }
        }
    }
    return matches;
}

/// Canonical "API surface" prior: shallow ids name prominent, documented
/// entities; ids nesting five or more segments are internal implementation
/// details (`std.zig.Zir.Inst.Tag.*`) that would otherwise win by repeating a
/// query term in their qualified name. Additive, query-independent.
fn depthPrior(graph_node: *const graph.Node) f32 {
    const depth = idDepth(graph_node.id);
    if (depth <= 2) return ranking.depth_shallow_prior;
    if (depth == 3) return ranking.depth_mid_prior;
    if (depth > 4) return -ranking.depth_deep_penalty * @as(f32, @floatFromInt(depth - 4));
    return 0.0;
}

/// True when `needle` occurs verbatim (case-sensitive) in title, summary, or
/// body. Streaming HTML is never consulted.
fn textContains(graph_node: *const graph.Node, needle: []const u8) bool {
    if (std.mem.indexOf(u8, graph_node.title, needle) != null) return true;
    if (graph_node.summary) |summary| {
        if (std.mem.indexOf(u8, summary, needle) != null) return true;
    }
    if (graph_node.body) |body| {
        if (std.mem.indexOf(u8, body, needle) != null) return true;
    }
    return false;
}

/// Earliest case-insensitive occurrence of any query term in `text`.
fn findEarliest(text: []const u8, terms: []const []const u8) ?usize {
    var earliest: ?usize = null;
    for (terms) |term| {
        if (term.len == 0 or term.len > text.len) continue;
        var i: usize = 0;
        while (i + term.len <= text.len) : (i += 1) {
            if (std.ascii.eqlIgnoreCase(text[i .. i + term.len], term)) {
                if (earliest == null or i < earliest.?) earliest = i;
                break;
            }
        }
    }
    return earliest;
}

/// Moves `start` backwards over UTF-8 continuation bytes so a window never
/// begins mid-code-point.
fn snapStart(text: []const u8, start: usize) usize {
    var s = @min(start, text.len);
    while (s > 0 and s < text.len and (text[s] & 0xC0) == 0x80) s -= 1;
    return s;
}

/// Moves `end` forwards over UTF-8 continuation bytes so a window never ends
/// mid-code-point; the caller clamps it to `text.len`.
fn snapEnd(text: []const u8, end: usize) usize {
    var e = @min(end, text.len);
    while (e < text.len and (text[e] & 0xC0) == 0x80) e += 1;
    return e;
}

/// The first searchable field with a term match, and the match offset.
const SnippetSource = struct { text: []const u8, at: usize };

fn snippetSource(terms: []const []const u8, graph_node: *const graph.Node) ?SnippetSource {
    if (graph_node.summary) |summary| {
        if (findEarliest(summary, terms)) |at| return .{ .text = summary, .at = at };
    }
    if (graph_node.body) |body| {
        if (findEarliest(body, terms)) |at| return .{ .text = body, .at = at };
    }
    return null;
}

/// Owned 240-byte snippet around the earliest matching term in summary, else
/// body. Single ellipsis characters are added only on clipped sides; an
/// unmatched node gets an owned empty slice. Text is plain, never HTML.
fn makeSnippet(
    allocator: std.mem.Allocator,
    terms: []const []const u8,
    graph_node: *const graph.Node,
) ![]const u8 {
    const source = snippetSource(terms, graph_node) orelse return allocator.dupe(u8, "");
    const field = source.text;

    var start = snapStart(field, source.at -| ranking.snippet_bytes / 2);
    var end = snapEnd(field, start + ranking.snippet_bytes);
    if (source.at + 1 > end and end < field.len) {
        // Degenerate wide match: keep the match inside the window.
        end = snapEnd(field, source.at + ranking.snippet_bytes);
        start = snapStart(field, end -| ranking.snippet_bytes);
    }
    const clipped_start = start > 0;
    const clipped_end = end < field.len;

    var owned = std.ArrayList(u8).empty;
    errdefer owned.deinit(allocator);
    try owned.ensureTotalCapacity(allocator, ranking.snippet_bytes + 2 * ranking.ellipsis.len);
    if (clipped_start) try owned.appendSlice(allocator, ranking.ellipsis);
    try owned.appendSlice(allocator, field[start..end]);
    if (clipped_end) try owned.appendSlice(allocator, ranking.ellipsis);
    return owned.toOwnedSlice(allocator);
}

/// Appends `hit`, releasing its owned snippet if the append fails.
fn appendOwnedHit(
    allocator: std.mem.Allocator,
    hits: *std.ArrayList(Hit),
    hit: Hit,
) !void {
    hits.append(allocator, hit) catch |err| {
        allocator.free(hit.snippet);
        return err;
    };
}

/// The owner of an example: its `example_of` edge target, else its
/// `member_of` target when the graph has no ownership edge. Returns null when
/// neither edge exists, so an orphan example stays a normal hit.
fn exampleOwner(self: *const Engine, example: u32) ?u32 {
    var member_owner: ?u32 = null;
    for (self.decoded.graph.edges.items) |edge| {
        if (edge.src != example) continue;
        switch (edge.kind) {
            .example_of => return edge.dst,
            .member_of => {
                if (member_owner == null) member_owner = edge.dst;
            },
            else => {},
        }
    }
    return member_owner;
}

/// True when the caller explicitly asked for example nodes. The main list then
/// keeps examples as ordinary hits; otherwise they collapse into their owners.
fn filterRequestsExamples(filter: query.Filter) bool {
    for (filter.kinds) |kind| {
        if (kind == .example) return true;
    }
    return false;
}

const CollapsedExamples = struct {
    best_score: f32,
    matched_fields: u8,
    count: u32,
    representative: u32,
};

/// Plan conformance: "Collapse example hits into their owner for the main list,
/// but keep a count and a representative example." Each example hit is replaced
/// by its owner; the owner's score becomes the maximum of its examples' scores.
/// An owner already present keeps its own components and is raised through
/// `collapsed`; an owner introduced only by examples is synthesized with
/// `score = best example score`. `example_count` and `example_node` (the
/// highest-ranked representative) stay discoverable on the surviving hit.
///
/// Filters are applied to the emitted owner too: a group whose owner fails the
/// filter is dropped rather than leaking a hit outside the requested domain.
/// The resolved exact target is never collapsed, and examples are left alone
/// when the filter explicitly targets `.example` (the `examples` command).
fn collapseExamples(
    self: *Engine,
    allocator: std.mem.Allocator,
    candidates: *std.ArrayList(Candidate),
    filter: query.Filter,
    exact_node: ?u32,
) !void {
    var aggregates = std.AutoHashMap(u32, CollapsedExamples).init(allocator);
    defer aggregates.deinit();
    // First-seen owner order feeds the final sort deterministically; the hash
    // map itself is never iterated for output.
    var owners = std.ArrayList(u32).empty;
    defer owners.deinit(allocator);
    var kept = std.ArrayList(Candidate).empty;
    errdefer kept.deinit(allocator);

    for (candidates.items) |candidate| {
        if (candidate.node == exact_node) {
            try kept.append(allocator, candidate);
            continue;
        }
        const graph_node = &self.decoded.graph.nodes.items[candidate.node];
        if (graph_node.kind != .example) {
            try kept.append(allocator, candidate);
            continue;
        }
        const owner = exampleOwner(self, candidate.node) orelse {
            try kept.append(allocator, candidate);
            continue;
        };
        if (!query.passesFilter(&self.decoded.graph.nodes.items[owner], filter)) continue;

        const gop = try aggregates.getOrPut(owner);
        if (gop.found_existing) {
            gop.value_ptr.best_score = @max(gop.value_ptr.best_score, candidate.score());
            gop.value_ptr.matched_fields |= candidate.matched_fields;
            gop.value_ptr.count += 1;
        } else {
            gop.value_ptr.* = .{
                .best_score = candidate.score(),
                .matched_fields = candidate.matched_fields,
                .count = 1,
                .representative = candidate.node,
            };
            try owners.append(allocator, owner);
        }
    }

    for (owners.items) |owner| {
        const aggregate = aggregates.get(owner).?;
        var merged = false;
        for (kept.items) |*candidate| {
            if (candidate.node != owner) continue;
            if (aggregate.best_score > candidate.score()) {
                candidate.collapsed += aggregate.best_score - candidate.score();
            }
            candidate.matched_fields |= aggregate.matched_fields;
            candidate.example_count += aggregate.count;
            if (candidate.example_node == null) candidate.example_node = aggregate.representative;
            merged = true;
            break;
        }
        if (merged) continue;
        try kept.append(allocator, .{
            .node = owner,
            .collapsed = aggregate.best_score,
            .matched_fields = aggregate.matched_fields,
            .example_count = aggregate.count,
            .example_node = aggregate.representative,
        });
    }

    candidates.deinit(allocator);
    candidates.* = kept;
}

/// Appends one-hop graph context after the ranked hits. Existing order, scores,
/// and snippets are untouched; appended hits carry half the parent's score,
/// `exact = false`, `matched_fields = 0`, and an owned empty snippet.
fn appendExpanded(
    self: *Engine,
    allocator: std.mem.Allocator,
    hits: *std.ArrayList(Hit),
) !void {
    const edge_kinds = [_]graph.EdgeKind{ .contains, .member_of, .example_of, .references };
    const ranked_len = hits.items.len;
    var appended: usize = 0;
    var parent_i: usize = 0;
    while (parent_i < ranked_len and appended < ranking.expand_total_cap) : (parent_i += 1) {
        const parent = hits.items[parent_i];
        const neighbors = explore.neighbors(
            &self.decoded,
            allocator,
            parent.node,
            1,
            &edge_kinds,
            ranking.expand_per_parent_cap,
        ) catch |err| switch (err) {
            error.InvalidNode => continue,
            else => return err,
        };
        defer explore.deinitNeighbors(allocator, neighbors);

        for (neighbors) |neighbor| {
            if (appended >= ranking.expand_total_cap) break;
            var seen = false;
            for (hits.items) |existing| {
                if (existing.node == neighbor.node) {
                    seen = true;
                    break;
                }
            }
            if (seen) continue;

            const snippet = try allocator.dupe(u8, "");
            hits.append(allocator, .{
                .node = neighbor.node,
                .score = ranking.expand_score_factor * parent.score,
                .exact = false,
                .matched_fields = 0,
                .snippet = snippet,
            }) catch |err| {
                allocator.free(snippet);
                return err;
            };
            appended += 1;
        }
    }
}

/// Runs `raw` through parse, routing, scoring, filtering, ordering, snippet
/// extraction, and optional one-hop expansion. See `ranking` for every
/// assembly constant. The caller owns the returned query and snippets; release
/// them with `deinitResponse`.
pub fn search(self: *Engine, raw: []const u8, opts: query.SearchOptions) !SearchResponse {
    const allocator = self.allocator;
    var parsed = try query.parse(allocator, raw);
    errdefer query.deinit(allocator, &parsed);

    // `.exact` and `.auto` resolve the trimmed query; `.bm25` never routes an
    // exact target. Filters apply to the exact target too, before truncation.
    const exact_node: ?u32 = blk: {
        if (opts.mode == .bm25) break :blk null;
        const idx = resolveExactForClass(self, parsed.raw, parsed.class) orelse break :blk null;
        if (!query.passesFilter(&self.decoded.graph.nodes.items[idx], opts.filter)) break :blk null;
        break :blk idx;
    };
    const limit: usize = @intCast(std.math.clamp(opts.limit, ranking.min_limit, ranking.max_limit));

    var hits: std.ArrayList(Hit) = .empty;
    errdefer {
        for (hits.items) |hit| allocator.free(hit.snippet);
        hits.deinit(allocator);
    }

    // `.exact` returns only the resolved target (zero or one hit) and never
    // falls back to BM25. `--expand` is honoured in this mode too: the result is
    // still the exact target first, followed by its bounded one-hop context
    // (or nothing when nothing resolved). SEARCH.md documents this choice.
    if (opts.mode == .exact) {
        if (exact_node) |idx| {
            const snippet = try makeSnippet(allocator, parsed.terms, &self.decoded.graph.nodes.items[idx]);
            try appendOwnedHit(allocator, &hits, .{
                .node = idx,
                .score = ranking.params.exact_boost,
                .exact = true,
                .matched_fields = 0,
                .snippet = snippet,
                .exact_boost = ranking.params.exact_boost,
            });
        }
        if (opts.expand) try appendExpanded(self, allocator, &hits);
        return .{
            .allocator = allocator,
            .query = parsed,
            .hits = try hits.toOwnedSlice(allocator),
        };
    }

    // Collapse duplicate query terms for coverage while preserving duplicate
    // scoring: `scoreTerm` is linear in the term score, so `score * count`
    // equals summing the duplicate. Distinct terms stay in query order.
    var unique_terms: std.ArrayList([]const u8) = .empty;
    defer unique_terms.deinit(allocator);
    var multiplicities: std.ArrayList(u32) = .empty;
    defer multiplicities.deinit(allocator);
    var term_positions = std.StringHashMap(usize).init(allocator);
    defer term_positions.deinit();
    // Terms with a posting are *scorable*; terms the index never saw cannot be
    // matched by anyone. Coverage compares against this count so a node that
    // matches every scorable term still earns the coordination boost.
    var scorable_weight: f32 = 0.0;
    for (parsed.terms) |term| {
        const gop = try term_positions.getOrPut(term);
        if (gop.found_existing) {
            multiplicities.items[gop.value_ptr.*] += 1;
        } else {
            gop.value_ptr.* = unique_terms.items.len;
            try unique_terms.append(allocator, term);
            try multiplicities.append(allocator, 1);
        }
    }
    for (unique_terms.items) |term| {
        if (score.termDocFreq(&self.decoded, term) > 0) {
            scorable_weight += termWeight(parsed.class, term);
        }
    }

    // BM25F over every distinct scoring term, summed per node. `scoreTerm`
    // results are node-ordered; the accumulator adds them in query order, then
    // the final list is sorted explicitly.
    var accumulator = Accumulator.init(allocator);
    defer accumulator.deinit();
    var term_scores: std.ArrayList(score.TermScore) = .empty;
    defer term_scores.deinit(self.decoded.allocator);

    for (unique_terms.items, multiplicities.items) |term, multiplicity| {
        term_scores.clearRetainingCapacity();
        try score.scoreTerm(&self.decoded, term, self.avg_field_len, ranking.params, &term_scores);
        const weight = termWeight(parsed.class, term);
        for (term_scores.items) |term_score| {
            const candidate_node = &self.decoded.graph.nodes.items[term_score.node];
            if (!query.passesFilter(candidate_node, opts.filter)) continue;
            try accumulator.addTermScore(term_score, multiplicity, weight);
        }
    }

    // An exact target still contributes its BM25F score; when nothing matched
    // it is synthesized so the exact boost can rank it.
    if (exact_node) |idx| try accumulator.ensure(idx);

    for (accumulator.candidates.items) |*candidate| {
        const candidate_node = &self.decoded.graph.nodes.items[candidate.node];
        // Grammar and builtin queries name a node family: promote that family
        // and do not let same-named langref sections win by document prior.
        const family_class = parsed.class == .grammar or parsed.class == .builtin;
        candidate.routing = classBoost(parsed.class, candidate_node, candidate.matched_fields);
        if (!family_class) {
            candidate.routing += kindPrior(candidate_node) + depthPrior(candidate_node) +
                titleExactBoost(candidate_node, unique_terms.items);
            // Quoted titles mark synthetic/index helper symbols
            // (`std.array_hash_map."sort"`), not documented API.
            if (candidate_node.kind == .symbol and
                std.mem.indexOfScalar(u8, candidate_node.title, '"') != null)
            {
                candidate.routing -= ranking.quoted_title_penalty;
            }
            // A symbol that matches every scorable query term beats a broader
            // module/doc that only shares one of them.
            if (candidate_node.kind == .symbol and scorable_weight > 0.0 and
                candidate.matched_weight >= scorable_weight)
            {
                candidate.routing += ranking.full_coverage_symbol_boost;
            }
        }
        candidate.routing += nameFamilyTitleBoost(allocator, candidate_node, unique_terms.items);
        if (exact_node != null and candidate.node == exact_node.?) {
            candidate.exact = ranking.params.exact_boost;
        }
        if (parsed.quoted) |phrase| {
            if (phrase.len > 0 and textContains(candidate_node, phrase)) {
                candidate.phrase = ranking.params.phrase_boost * candidate.best_term_score;
            }
        }
        if (scorable_weight > 0.0 and candidate.matched_weight > 0.0) {
            candidate.coverage = ranking.coverage_boost *
                candidate.matched_weight / scorable_weight;
        }
    }
    std.mem.sort(Candidate, accumulator.candidates.items, {}, candidateRankLessThan);

    // Plan conformance: examples are collapsed into their owners for the main
    // list unless the filter explicitly targets `.example`. Collapsing happens
    // before the exact-first pass and truncation, so `--limit` counts owners.
    if (!filterRequestsExamples(opts.filter)) {
        try collapseExamples(self, allocator, &accumulator.candidates, opts.filter, exact_node);
        std.mem.sort(Candidate, accumulator.candidates.items, {}, candidateRankLessThan);
    }

    // In `.auto`, a resolved exact target is emitted first; the rest keep
    // `(score desc, node id asc)`.
    var ordered: std.ArrayList(Candidate) = .empty;
    defer ordered.deinit(allocator);
    if (exact_node) |idx| {
        var exact_position: usize = 0;
        for (accumulator.candidates.items, 0..) |candidate, i| {
            if (candidate.node == idx) {
                exact_position = i;
                break;
            }
        }
        try ordered.append(allocator, accumulator.candidates.items[exact_position]);
        for (accumulator.candidates.items, 0..) |candidate, i| {
            if (i != exact_position) try ordered.append(allocator, candidate);
        }
    } else {
        try ordered.appendSlice(allocator, accumulator.candidates.items);
    }
    if (ordered.items.len > limit) ordered.shrinkRetainingCapacity(limit);

    for (ordered.items) |candidate| {
        const candidate_node = &self.decoded.graph.nodes.items[candidate.node];
        const snippet = try makeSnippet(allocator, parsed.terms, candidate_node);
        try appendOwnedHit(allocator, &hits, .{
            .node = candidate.node,
            .score = candidate.score(),
            .exact = exact_node != null and candidate.node == exact_node.?,
            .matched_fields = candidate.matched_fields,
            .snippet = snippet,
            .bm25_score = candidate.bm25,
            .routing_boost = candidate.routing,
            .exact_boost = candidate.exact,
            .phrase_boost = candidate.phrase,
            .coverage_boost = candidate.coverage,
            .collapsed_boost = candidate.collapsed,
            .example_count = candidate.example_count,
            .example_node = candidate.example_node,
        });
    }

    if (opts.expand) try appendExpanded(self, allocator, &hits);

    return .{
        .allocator = allocator,
        .query = parsed,
        .hits = try hits.toOwnedSlice(allocator),
    };
}

/// Releases the parsed query and every owned snippet. The engine allocator is
/// the one recorded in `response`.
pub fn deinitResponse(self: *Engine, response: *SearchResponse) void {
    _ = self;
    for (response.hits) |hit| response.allocator.free(hit.snippet);
    response.allocator.free(response.hits);
    query.deinit(response.allocator, &response.query);
    response.* = undefined;
}

/// One ranked search result. `node` is a graph index; `snippet` is owned by the
/// allocator passed to `Engine.init`.
pub const Hit = struct {
    node: u32,
    score: f32,
    exact: bool,
    matched_fields: u8,
    snippet: []const u8,
    /// Optional score breakdown for `--explain`: `score` is the sum of these
    /// components (plus the parent-derived score of `--expand` tail hits, which
    /// leave the components at zero). They are additive public fields with
    /// defaults so the frozen five-field shape stays source-compatible.
    bm25_score: f32 = 0.0,
    routing_boost: f32 = 0.0,
    exact_boost: f32 = 0.0,
    phrase_boost: f32 = 0.0,
    coverage_boost: f32 = 0.0,
    /// Example-collapse component: the amount by which the owner's score was
    /// raised to the best collapsed example's score.
    collapsed_boost: f32 = 0.0,
    /// Number of example hits collapsed into this owner, and the highest-ranked
    /// representative example's graph index. Zero/null when no example was
    /// collapsed. JSON leaves these out (frozen shape); the human renderer may
    /// show "N examples".
    example_count: u32 = 0,
    example_node: ?u32 = null,
};

/// One assembled response. The parsed query and every snippet are owned by
/// `allocator`; free with `deinitResponse` (assembly task).
pub const SearchResponse = struct {
    allocator: std.mem.Allocator,
    query: query.ParsedQuery,
    hits: []Hit,
};

/// A decoded artifact ready for search. `decoded` is owned by value and
/// released by `deinit`; `avg_field_len` is the per-field mean token count over
/// `decoded.index.doc_count`, computed once in `init`.
pub const Engine = struct {
    allocator: std.mem.Allocator,
    decoded: zhg.Decoded,
    avg_field_len: index.FieldLengths,
};

/// Decodes `artifact_bytes` and derives the per-field average lengths. The
/// decoder deep-copies everything, so the caller may free the bytes as soon as
/// this returns.
pub fn init(allocator: std.mem.Allocator, artifact_bytes: []const u8) !Engine {
    var decoded = try zhg.decode(allocator, artifact_bytes);
    errdefer decoded.deinit();
    return .{
        .allocator = allocator,
        .decoded = decoded,
        .avg_field_len = averageFieldLengths(&decoded.index),
    };
}

pub fn deinit(self: *Engine) void {
    self.decoded.deinit();
    self.* = undefined;
}

/// The graph node at `idx`. `idx` must come from this engine (a graph index or
/// a resolved identifier).
pub fn node(self: *const Engine, idx: u32) *const graph.Node {
    return &self.decoded.graph.nodes.items[idx];
}

/// Resolves `needle` (surrounding ASCII whitespace ignored) against, in order:
/// the canonical id namespace, the export alias namespace, and finally an
/// exact, case-sensitive title match.
///
/// Titles are not unique, so the title pass is a deterministic linear scan in
/// node insertion order and returns the first match; no extra title map is
/// built in `init`, which keeps init allocation-free and the engine small. The
/// id/alias passes use the graph's own hash maps, so only a non-id query pays
/// the scan.
pub fn resolveExact(self: *const Engine, needle: []const u8) ?u32 {
    const trimmed = std.mem.trim(u8, needle, " \t\r\n");
    if (trimmed.len == 0) return null;

    const g = &self.decoded.graph;
    if (g.id_index.get(trimmed)) |idx| return idx;
    if (g.alias_index.get(trimmed)) |idx| return idx;
    for (g.nodes.items, 0..) |candidate, idx| {
        if (std.mem.eql(u8, candidate.title, trimmed)) return @intCast(idx);
    }
    return null;
}

/// Class-aware exact routing used by `search`. The frozen `resolveExact` keeps
/// its id -> alias -> title order; for a `builtin`-class query (`@intCast`) the
/// `builtin:` node is the canonical target, not the langref section whose alias
/// shares the bare name. Grammar ids are already unique. Other classes use
/// `resolveExact` unchanged.
fn resolveExactForClass(self: *const Engine, needle: []const u8, class: query.QueryClass) ?u32 {
    if (class == .builtin) {
        var buf: [256]u8 = undefined;
        const trimmed = std.mem.trim(u8, needle, " \t\r\n");
        if (trimmed.len + "builtin:".len <= buf.len) {
            const prefixed = std.fmt.bufPrint(&buf, "builtin:{s}", .{trimmed}) catch null;
            if (prefixed) |id| {
                if (self.decoded.graph.id_index.get(id)) |idx| return idx;
            }
        }
    }
    return resolveExact(self, needle);
}

/// Mean per-field token count over `index.doc_count`. A zero document count
/// yields all zeros; a field with a zero total (or no positive mean) stays 0.
fn averageFieldLengths(idx: *const index.Index) index.FieldLengths {
    var averages: index.FieldLengths = .{ 0.0, 0.0, 0.0, 0.0, 0.0, 0.0 };
    if (idx.doc_count == 0) return averages;

    var totals: [6]f64 = .{ 0.0, 0.0, 0.0, 0.0, 0.0, 0.0 };
    for (idx.field_lengths) |lengths| {
        for (0..6) |field| totals[field] += lengths[field];
    }
    const denominator: f64 = @floatFromInt(idx.doc_count);
    for (0..6) |field| {
        if (totals[field] > 0.0) averages[field] = @floatCast(totals[field] / denominator);
    }
    return averages;
}

/// Builds a tiny searchable artifact: `std.ArrayList` with an exported alias,
/// `std.ArrayListUnmanaged`, and the `lang:Optionals` concept. The caller owns
/// the returned encoded bytes.
fn encodeFixture(allocator: std.mem.Allocator) ![]u8 {
    var g = graph.Graph.init(allocator);
    defer g.deinit();
    _ = try g.addNode(.{
        .id = "std.ArrayList",
        .kind = .symbol,
        .title = "ArrayList",
        .qualified_name = "std.ArrayList",
        .summary = "A contiguous growable array type.",
        .source_path = "lib/std/array_list.zig",
        .source_line = 1,
        .aliases = &.{"std.array_list.ArrayList"},
    });
    _ = try g.addNode(.{
        .id = "std.ArrayListUnmanaged",
        .kind = .symbol,
        .title = "ArrayListUnmanaged",
        .qualified_name = "std.ArrayListUnmanaged",
        .summary = "An unmanaged growable array.",
        .source_path = "lib/std/array_list.zig",
        .source_line = 300,
        .aliases = &.{"std.array_list.ArrayListUnmanaged"},
    });
    _ = try g.addNode(.{
        .id = "lang:Optionals",
        .kind = .concept,
        .title = "Optionals",
        .summary = "Null safety through ?T values.",
        .source_path = "doc/langref.html",
        .source_line = 10,
    });

    var idx = try index.build(allocator, &g);
    defer idx.deinit(allocator);

    const artifact = zhg.Artifact{
        .graph = &g,
        .index = &idx,
        .productions = &.{},
        .stats = .{
            .nodes = 0,
            .edges = 0,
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

/// Builds an empty artifact, to pin down the zero-document average behavior.
fn encodeEmptyFixture(allocator: std.mem.Allocator) ![]u8 {
    var g = graph.Graph.init(allocator);
    defer g.deinit();
    const empty_index = index.Index{
        .terms = &.{},
        .doc_lengths = &.{},
        .field_lengths = &.{},
        .doc_count = 0,
        .avg_length = 0.0,
    };
    const artifact = zhg.Artifact{
        .graph = &g,
        .index = &empty_index,
        .productions = &.{},
        .stats = .{
            .nodes = 0,
            .edges = 0,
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

test "search_engine resolves canonical ids, aliases, and exact titles" {
    const bytes = try encodeFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);

    var engine = try init(std.testing.allocator, bytes);
    defer deinit(&engine);

    // Canonical id.
    try std.testing.expectEqual(@as(?u32, 0), resolveExact(&engine, "std.ArrayList"));
    // Exported alias, resolved through the graph alias namespace.
    try std.testing.expectEqual(@as(?u32, 0), resolveExact(&engine, "std.array_list.ArrayList"));
    // A second canonical id, with its own alias.
    try std.testing.expectEqual(@as(?u32, 1), resolveExact(&engine, "std.ArrayListUnmanaged"));
    try std.testing.expectEqual(@as(?u32, 1), resolveExact(&engine, "std.array_list.ArrayListUnmanaged"));
    // Exact, case-sensitive title.
    try std.testing.expectEqual(@as(?u32, 0), resolveExact(&engine, "ArrayList"));
    try std.testing.expectEqual(@as(?u32, 1), resolveExact(&engine, "ArrayListUnmanaged"));
    try std.testing.expectEqual(@as(?u32, 2), resolveExact(&engine, "Optionals"));

    // Wrong case does not resolve exactly.
    try std.testing.expectEqual(@as(?u32, null), resolveExact(&engine, "stdlib.ArrayList"));
    try std.testing.expectEqual(@as(?u32, null), resolveExact(&engine, "arraylist"));
    try std.testing.expectEqual(@as(?u32, null), resolveExact(&engine, "optionals"));
    // Unknown identifiers do not resolve.
    try std.testing.expectEqual(@as(?u32, null), resolveExact(&engine, "std.Nope"));
    try std.testing.expectEqual(@as(?u32, null), resolveExact(&engine, ""));
}

test "search_engine exposes nodes and averages field lengths" {
    const bytes = try encodeFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);

    var engine = try init(std.testing.allocator, bytes);
    defer deinit(&engine);

    try std.testing.expectEqualStrings("std.ArrayList", node(&engine, 0).id);
    try std.testing.expectEqualStrings("ArrayList", node(&engine, 0).title);
    try std.testing.expectEqual(graph.NodeKind.symbol, node(&engine, 0).kind);
    try std.testing.expectEqualStrings("lang:Optionals", node(&engine, 2).id);

    // Average field lengths are the per-field means over doc_count.
    try std.testing.expectEqual(@as(u32, 3), engine.decoded.index.doc_count);
    var want: [6]f32 = undefined;
    for (0..6) |field| {
        var total: f64 = 0;
        for (engine.decoded.index.field_lengths) |lengths| total += lengths[field];
        want[field] = @floatCast(total / 3.0);
    }
    try std.testing.expectEqualSlices(f32, &want, &engine.avg_field_len);
    // A non-empty title column really has a positive mean.
    try std.testing.expect(engine.avg_field_len[0] > 0.0);
}

test "search_engine handles an empty artifact" {
    const bytes = try encodeEmptyFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);

    var engine = try init(std.testing.allocator, bytes);
    defer deinit(&engine);

    try std.testing.expectEqual(@as(u32, 0), engine.decoded.index.doc_count);
    try std.testing.expectEqualSlices(f32, &[_]f32{ 0.0, 0.0, 0.0, 0.0, 0.0, 0.0 }, &engine.avg_field_len);
    try std.testing.expectEqual(@as(?u32, null), resolveExact(&engine, "std.ArrayList"));
}

// ---------------------------------------------------------------------------
// Search fixtures and tests (W2 assembly).
// ---------------------------------------------------------------------------

/// Builds a small but complete search fixture. Node indices are stable and the
/// edges give `--expand` exactly one new neighbour for `lang:Optionals`.
fn encodeSearchFixture(allocator: std.mem.Allocator) ![]u8 {
    var g = graph.Graph.init(allocator);
    defer g.deinit();

    _ = try g.addNode(.{ // 0
        .id = "std.ArrayList",
        .kind = .symbol,
        .title = "ArrayList",
        .qualified_name = "std.ArrayList",
        .summary = "A contiguous growable array type.",
        .body = "ArrayList stores items contiguously.",
        .source_path = "lib/std/array_list.zig",
        .source_line = 1,
        .aliases = &.{"std.array_list.ArrayList"},
    });
    _ = try g.addNode(.{ // 1
        .id = "std.ArrayListUnmanaged",
        .kind = .symbol,
        .title = "ArrayListUnmanaged",
        .qualified_name = "std.ArrayListUnmanaged",
        .summary = "An unmanaged growable array.",
        .source_path = "lib/std/array_list.zig",
        .source_line = 300,
    });
    _ = try g.addNode(.{ // 2
        .id = "lang:Optionals",
        .kind = .concept,
        .title = "Optionals",
        .summary = "Null safety through ?T values.",
        .source_path = "doc/langref.html",
        .source_line = 10,
    });
    _ = try g.addNode(.{ // 3
        .id = "std.ArrayList.append",
        .kind = .symbol,
        .title = "append",
        .summary = "Append an item.",
        .body = "Append one item to the growable array. ArrayList append is amortized O(1).",
        .source_path = "lib/std/array_list.zig",
        .source_line = 100,
    });
    _ = try g.addNode(.{ // 4
        .id = "std.Io.File",
        .kind = .symbol,
        .title = "File",
        .summary = "An open file handle.",
        .source_path = "lib/std/Io.zig",
        .source_line = 50,
    });
    _ = try g.addNode(.{ // 5
        .id = "lang:Arrays",
        .kind = .section,
        .title = "Arrays",
        .summary = "Growable arrays and array literals.",
        .source_path = "doc/langref.html",
        .source_line = 20,
    });
    _ = try g.addNode(.{ // 6
        .id = "grammar:Expr",
        .kind = .grammar,
        .title = "Expr",
        .summary = "grammar expr production",
        .source_path = "doc/langref.html",
        .source_line = 30,
    });
    _ = try g.addNode(.{ // 7
        .id = "builtin:@intCast",
        .kind = .builtin,
        .title = "@intCast",
        .summary = "Cast an integer.",
        .source_path = "doc/langref.html",
        .source_line = 40,
    });
    _ = try g.addNode(.{ // 8
        .id = "usr.Expr",
        .kind = .symbol,
        .title = "Expr",
        .body = "expr expr expr expr expr expr expr expr",
        .source_path = "src/expr.zig",
        .source_line = 1,
    });
    _ = try g.addNode(.{ // 9
        .id = "usr.intCast",
        .kind = .symbol,
        .title = "intCast",
        .body = "intcast int cast intcast int cast intcast int cast intcast",
        .source_path = "src/int_cast.zig",
        .source_line = 1,
    });
    _ = try g.addNode(.{ // 10
        .id = "std.LongBody",
        .kind = .symbol,
        .title = "LongBody",
        .body = "ééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééééé needle üüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüüü",
        .source_path = "src/long.zig",
        .source_line = 1,
    });
    _ = try g.addNode(.{ // 11
        .id = "lang:Defer",
        .kind = .section,
        .title = "defer",
        .summary = "Cleanup on scope exit.",
        .body = "defer runs at scope exit.",
        .source_path = "doc/langref.html",
        .source_line = 60,
    });
    // Example-collapse fixture: two examples owned by `std.Io.File` and one
    // orphan. Identical field lengths make the two owned examples tie, so the
    // representative is the lower node index (12) deterministically.
    _ = try g.addNode(.{ // 12
        .id = "examples:File.read",
        .kind = .example,
        .title = "Read a file",
        .summary = "pixelpeek shows reading.",
        .body = "pixelpeek read file example",
        .source_path = "doc/examples/file.zig",
        .source_line = 1,
    });
    _ = try g.addNode(.{ // 13
        .id = "examples:File.write",
        .kind = .example,
        .title = "Write a file",
        .summary = "pixelpeek shows writing.",
        .body = "pixelpeek write file sample",
        .source_path = "doc/examples/file.zig",
        .source_line = 20,
    });
    _ = try g.addNode(.{ // 14
        .id = "examples:Orphan",
        .kind = .example,
        .title = "Orphan example",
        .summary = "pixelpeek orphan.",
        .body = "pixelpeek orphan",
        .source_path = "doc/examples/orphan.zig",
        .source_line = 1,
    });

    try g.addEdge(2, 4, .references, 1.0, "fixture");
    try g.addEdge(0, 3, .contains, 1.0, "fixture");
    try g.addEdge(12, 4, .example_of, 1.0, "fixture");
    try g.addEdge(13, 4, .example_of, 1.0, "fixture");

    var idx = try index.build(allocator, &g);
    defer idx.deinit(allocator);

    const artifact = zhg.Artifact{
        .graph = &g,
        .index = &idx,
        .productions = &.{},
        .stats = .{
            .nodes = 0,
            .edges = 0,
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

fn hitIndex(response: SearchResponse, graph_node: u32) ?usize {
    for (response.hits, 0..) |hit, i| {
        if (hit.node == graph_node) return i;
    }
    return null;
}

test "search_engine exact id outranks a fuzzy body hit" {
    const bytes = try encodeSearchFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    var engine = try init(std.testing.allocator, bytes);
    defer deinit(&engine);

    var response = try search(&engine, "std.ArrayList", .{});
    defer deinitResponse(&engine, &response);

    try std.testing.expect(response.hits.len >= 2);
    try std.testing.expectEqual(@as(u32, 0), response.hits[0].node);
    try std.testing.expect(response.hits[0].exact);
    const fuzzy = hitIndex(response, 3).?;
    try std.testing.expect(fuzzy > 0);
    try std.testing.expect(response.hits[0].score > response.hits[fuzzy].score);
    try std.testing.expect(response.hits[fuzzy].matched_fields & index.fieldBit(.body) != 0);

    // `.bm25` skips exact routing entirely: same candidates, no exact flags.
    var fuzzy_only = try search(&engine, "std.ArrayList", .{ .mode = .bm25 });
    defer deinitResponse(&engine, &fuzzy_only);
    for (fuzzy_only.hits) |hit| try std.testing.expect(!hit.exact);
}

test "search_engine mode exact returns only the resolved target" {
    const bytes = try encodeSearchFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    var engine = try init(std.testing.allocator, bytes);
    defer deinit(&engine);

    var response = try search(&engine, "Optionals", .{ .mode = .exact });
    defer deinitResponse(&engine, &response);
    try std.testing.expectEqual(@as(usize, 1), response.hits.len);
    try std.testing.expectEqual(@as(u32, 2), response.hits[0].node);
    try std.testing.expect(response.hits[0].exact);
    try std.testing.expectApproxEqAbs((score.Params{}).exact_boost, response.hits[0].score, 1e-6);
    // The snippet only scans summary/body, so a title-only exact match is empty.
    try std.testing.expectEqual(@as(usize, 0), response.hits[0].snippet.len);

    // Exact mode never falls back to BM25.
    var missing = try search(&engine, "zzzznotfound", .{ .mode = .exact });
    defer deinitResponse(&engine, &missing);
    try std.testing.expectEqual(@as(usize, 0), missing.hits.len);
}

test "search_engine filters by kind and module prefix before truncation" {
    const bytes = try encodeSearchFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    var engine = try init(std.testing.allocator, bytes);
    defer deinit(&engine);

    var symbols = try search(&engine, "array", .{ .filter = .{ .kinds = &.{.symbol} } });
    defer deinitResponse(&engine, &symbols);
    try std.testing.expect(symbols.hits.len >= 2);
    for (symbols.hits) |hit| {
        try std.testing.expectEqual(graph.NodeKind.symbol, node(&engine, hit.node).kind);
        try std.testing.expect(hit.node != 5);
    }

    var sections = try search(&engine, "array", .{ .filter = .{ .kinds = &.{.section} } });
    defer deinitResponse(&engine, &sections);
    try std.testing.expectEqual(@as(usize, 1), sections.hits.len);
    try std.testing.expectEqual(@as(u32, 5), sections.hits[0].node);

    // A filtered-out exact target yields an empty exact response.
    var filtered_exact = try search(&engine, "Optionals", .{
        .mode = .exact,
        .filter = .{ .kinds = &.{.symbol} },
    });
    defer deinitResponse(&engine, &filtered_exact);
    try std.testing.expectEqual(@as(usize, 0), filtered_exact.hits.len);

    var std_only = try search(&engine, "array", .{ .filter = .{ .module_prefix = "std." } });
    defer deinitResponse(&engine, &std_only);
    try std.testing.expect(std_only.hits.len >= 2);
    for (std_only.hits) |hit| {
        try std.testing.expect(std.mem.startsWith(u8, node(&engine, hit.node).id, "std."));
    }

    var lang_only = try search(&engine, "array", .{
        .filter = .{ .module_prefix = "lang:" },
        .mode = .bm25,
    });
    defer deinitResponse(&engine, &lang_only);
    try std.testing.expectEqual(@as(usize, 1), lang_only.hits.len);
    try std.testing.expectEqual(@as(u32, 5), lang_only.hits[0].node);
}

test "search_engine clamps the limit to 1..50" {
    const bytes = try encodeSearchFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    var engine = try init(std.testing.allocator, bytes);
    defer deinit(&engine);

    var two = try search(&engine, "array", .{ .limit = 2 });
    defer deinitResponse(&engine, &two);
    try std.testing.expectEqual(@as(usize, 2), two.hits.len);

    // Zero is clamped up to one.
    var one = try search(&engine, "array", .{ .limit = 0 });
    defer deinitResponse(&engine, &one);
    try std.testing.expectEqual(@as(usize, 1), one.hits.len);

    // Oversized limits saturate at the hard maximum, never above it.
    var capped = try search(&engine, "array", .{ .limit = 9999 });
    defer deinitResponse(&engine, &capped);
    try std.testing.expect(capped.hits.len <= 50);
}

test "search_engine repeat runs are deterministic" {
    const bytes = try encodeSearchFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    var engine = try init(std.testing.allocator, bytes);
    defer deinit(&engine);

    var first = try search(&engine, "growable array", .{});
    defer deinitResponse(&engine, &first);
    var second = try search(&engine, "growable array", .{});
    defer deinitResponse(&engine, &second);

    try std.testing.expectEqual(first.hits.len, second.hits.len);
    for (first.hits, second.hits) |a, b| {
        try std.testing.expectEqual(a.node, b.node);
        try std.testing.expectEqual(a.score, b.score);
        try std.testing.expectEqual(a.exact, b.exact);
        try std.testing.expectEqual(a.matched_fields, b.matched_fields);
        try std.testing.expectEqualStrings(a.snippet, b.snippet);
    }
}

test "search_engine empty result is not an error" {
    const bytes = try encodeSearchFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    var engine = try init(std.testing.allocator, bytes);
    defer deinit(&engine);

    var response = try search(&engine, "zzzznotfound", .{});
    defer deinitResponse(&engine, &response);
    try std.testing.expectEqual(@as(usize, 0), response.hits.len);
    try std.testing.expectEqualStrings("zzzznotfound", response.query.raw);
}

test "search_engine clips snippets on UTF-8 boundaries" {
    const bytes = try encodeSearchFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    var engine = try init(std.testing.allocator, bytes);
    defer deinit(&engine);

    var response = try search(&engine, "needle", .{});
    defer deinitResponse(&engine, &response);
    try std.testing.expectEqual(@as(usize, 1), response.hits.len);
    const snippet = response.hits[0].snippet;
    try std.testing.expect(std.mem.indexOf(u8, snippet, "needle") != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(snippet));
    // A 240-byte window plus one ellipsis character (3 bytes) each side.
    try std.testing.expect(snippet.len <= 240 + 2 * "…".len);
    try std.testing.expect(std.mem.startsWith(u8, snippet, "…"));
    try std.testing.expect(std.mem.endsWith(u8, snippet, "…"));
    // No partial UTF-8 code point leaked into the window.
    try std.testing.expect(std.mem.indexOf(u8, snippet, "\u{FFFD}") == null);
}

test "search_engine phrase bonus boosts a verbatim quoted phrase" {
    const bytes = try encodeSearchFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    var engine = try init(std.testing.allocator, bytes);
    defer deinit(&engine);

    var plain = try search(&engine, "growable array", .{});
    defer deinitResponse(&engine, &plain);
    var quoted = try search(&engine, "\"growable array\"", .{});
    defer deinitResponse(&engine, &quoted);

    const plain_hit = plain.hits[hitIndex(plain, 0).?];
    const quoted_hit = quoted.hits[hitIndex(quoted, 0).?];
    try std.testing.expect(quoted_hit.score > plain_hit.score);
    try std.testing.expect(!quoted_hit.exact);
    try std.testing.expectEqual(@as(f32, 0.0), plain_hit.phrase_boost);
    try std.testing.expect(quoted_hit.phrase_boost > 0.0);
    // Both query terms match, so the coordination-level boost applies.
    try std.testing.expectEqual(ranking.coverage_boost, plain_hit.coverage_boost);
    // `score` is exactly the sum of the explain components.
    try std.testing.expectApproxEqAbs(
        plain_hit.score,
        plain_hit.bm25_score + plain_hit.routing_boost + plain_hit.exact_boost +
            plain_hit.phrase_boost + plain_hit.coverage_boost + plain_hit.collapsed_boost,
        1e-5,
    );
    try std.testing.expectApproxEqAbs(
        quoted_hit.score,
        quoted_hit.bm25_score + quoted_hit.routing_boost + quoted_hit.exact_boost +
            quoted_hit.phrase_boost + quoted_hit.coverage_boost + quoted_hit.collapsed_boost,
        1e-5,
    );
}

test "search_engine class routing boosts grammar and builtin kinds" {
    const bytes = try encodeSearchFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    var engine = try init(std.testing.allocator, bytes);
    defer deinit(&engine);

    // A symbol with a much stronger body match would win on BM25 alone; the
    // grammar class boost lifts the grammar node, and the symbol stays present.
    var grammar = try search(&engine, "grammar:Expr", .{ .mode = .bm25 });
    defer deinitResponse(&engine, &grammar);
    try std.testing.expectEqual(@as(u32, 6), grammar.hits[0].node);
    try std.testing.expectEqual(ranking.grammar_kind_boost, grammar.hits[0].routing_boost);
    try std.testing.expect(hitIndex(grammar, 8) != null);

    var builtin = try search(&engine, "@intCast", .{ .mode = .bm25 });
    defer deinitResponse(&engine, &builtin);
    try std.testing.expectEqual(@as(u32, 7), builtin.hits[0].node);
    try std.testing.expect(hitIndex(builtin, 9) != null);
}

test "search_engine expand appends neighbours after the ranked hits" {
    const bytes = try encodeSearchFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    var engine = try init(std.testing.allocator, bytes);
    defer deinit(&engine);

    var base = try search(&engine, "Optionals", .{});
    defer deinitResponse(&engine, &base);
    try std.testing.expectEqual(@as(u32, 2), base.hits[0].node);

    var expanded = try search(&engine, "Optionals", .{ .expand = true });
    defer deinitResponse(&engine, &expanded);
    try std.testing.expect(expanded.hits.len > base.hits.len);

    // Existing hits keep their exact order and scores.
    for (base.hits, expanded.hits[0..base.hits.len]) |expected, actual| {
        try std.testing.expectEqual(expected.node, actual.node);
        try std.testing.expectEqual(expected.score, actual.score);
        try std.testing.expectEqual(expected.exact, actual.exact);
        try std.testing.expectEqual(expected.matched_fields, actual.matched_fields);
    }

    const appended = expanded.hits[base.hits.len..];
    try std.testing.expectEqual(@as(usize, 1), appended.len);
    try std.testing.expectEqual(@as(u32, 4), appended[0].node);
    try std.testing.expectApproxEqAbs(base.hits[0].score * 0.5, appended[0].score, 1e-6);
    try std.testing.expect(!appended[0].exact);
    try std.testing.expectEqual(@as(u8, 0), appended[0].matched_fields);
}

test "search_engine collapses example hits into their owner" {
    const bytes = try encodeSearchFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    var engine = try init(std.testing.allocator, bytes);
    defer deinit(&engine);

    // 12 and 13 are examples owned by std.Io.File (node 4); 14 is an orphan.
    var response = try search(&engine, "pixelpeek", .{});
    defer deinitResponse(&engine, &response);
    const owner = hitIndex(response, 4).?;
    const collapsed = response.hits[owner];
    try std.testing.expectEqual(graph.NodeKind.symbol, node(&engine, 4).kind);
    try std.testing.expectEqual(@as(u32, 2), collapsed.example_count);
    try std.testing.expectEqual(@as(?u32, 12), collapsed.example_node);
    try std.testing.expect(collapsed.collapsed_boost > 0.0);
    try std.testing.expect(!collapsed.exact);
    // `score` stays the sum of its explain components for a synthesized owner.
    try std.testing.expectApproxEqAbs(
        collapsed.score,
        collapsed.bm25_score + collapsed.routing_boost + collapsed.exact_boost +
            collapsed.phrase_boost + collapsed.coverage_boost + collapsed.collapsed_boost,
        1e-5,
    );
    try std.testing.expectApproxEqAbs(collapsed.collapsed_boost, collapsed.score, 1e-5);

    // An orphan example has no owner and stays a normal example hit.
    const orphan = hitIndex(response, 14).?;
    try std.testing.expectEqual(graph.NodeKind.example, node(&engine, 14).kind);
    try std.testing.expectEqual(@as(u32, 0), response.hits[orphan].example_count);
    try std.testing.expectEqual(@as(?u32, null), response.hits[orphan].example_node);

    // `--kind example` (the examples command) disables collapse.
    var examples_only = try search(&engine, "pixelpeek", .{ .filter = .{ .kinds = &.{.example} } });
    defer deinitResponse(&engine, &examples_only);
    try std.testing.expectEqual(@as(usize, 3), examples_only.hits.len);
    for (examples_only.hits) |hit| {
        try std.testing.expectEqual(graph.NodeKind.example, node(&engine, hit.node).kind);
        try std.testing.expectEqual(@as(u32, 0), hit.example_count);
    }

    // A filter that admits examples but rejects the owner drops the collapsed
    // group instead of leaking an out-of-domain hit.
    var module_examples = try search(&engine, "pixelpeek", .{
        .filter = .{ .module_prefix = "examples:" },
    });
    defer deinitResponse(&engine, &module_examples);
    try std.testing.expectEqual(@as(usize, 1), module_examples.hits.len);
    try std.testing.expectEqual(@as(u32, 14), module_examples.hits[0].node);

    // Truncation counts the collapsed owner as one hit, not as its examples.
    var limited = try search(&engine, "pixelpeek", .{ .limit = 1 });
    defer deinitResponse(&engine, &limited);
    try std.testing.expectEqual(@as(usize, 1), limited.hits.len);
    try std.testing.expectEqual(response.hits[0].node, limited.hits[0].node);
    try std.testing.expectEqual(response.hits[0].example_count, limited.hits[0].example_count);
}

test "search_engine mode exact honours expand" {
    const bytes = try encodeSearchFixture(std.testing.allocator);
    defer std.testing.allocator.free(bytes);
    var engine = try init(std.testing.allocator, bytes);
    defer deinit(&engine);

    var expanded = try search(&engine, "Optionals", .{ .mode = .exact, .expand = true });
    defer deinitResponse(&engine, &expanded);
    // Exact target first, then its bounded one-hop context.
    try std.testing.expectEqual(@as(usize, 2), expanded.hits.len);
    try std.testing.expectEqual(@as(u32, 2), expanded.hits[0].node);
    try std.testing.expect(expanded.hits[0].exact);
    try std.testing.expectApproxEqAbs(ranking.params.exact_boost, expanded.hits[0].score, 1e-6);
    try std.testing.expectEqual(@as(u32, 4), expanded.hits[1].node);
    try std.testing.expect(!expanded.hits[1].exact);
    try std.testing.expectApproxEqAbs(ranking.params.exact_boost * 0.5, expanded.hits[1].score, 1e-6);
    try std.testing.expectEqual(@as(u8, 0), expanded.hits[1].matched_fields);

    // Nothing resolved -> nothing to expand.
    var missing = try search(&engine, "zzzznotfound", .{ .mode = .exact, .expand = true });
    defer deinitResponse(&engine, &missing);
    try std.testing.expectEqual(@as(usize, 0), missing.hits.len);
}

// ---------------------------------------------------------------------------
// Real-artifact smoke test. Read-only: never rebuilds the artifact.
// ---------------------------------------------------------------------------

fn decodeRealArtifact(decoded: *zhg.Decoded) !bool {
    const io = std.Io.Threaded.global_single_threaded.io();
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, ".zig-cache/knowledge.zhg", std.testing.allocator, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    defer std.testing.allocator.free(bytes);
    decoded.* = try zhg.decode(std.testing.allocator, bytes);
    return true;
}

test "search_engine real artifact smoke: exact std.ArrayList and growable array" {
    var decoded: zhg.Decoded = undefined;
    if (!try decodeRealArtifact(&decoded)) return error.SkipZigTest;
    var engine = Engine{
        .allocator = std.testing.allocator,
        .decoded = decoded,
        .avg_field_len = averageFieldLengths(&decoded.index),
    };
    defer deinit(&engine);

    var exact = try search(&engine, "std.ArrayList", .{});
    defer deinitResponse(&engine, &exact);
    try std.testing.expect(exact.hits.len > 0);
    try std.testing.expect(exact.hits[0].exact);
    try std.testing.expectEqualStrings("std.ArrayList", node(&engine, exact.hits[0].node).id);
    // The canonical node is not graph index 0 in the real artifact, so assert
    // on the id (and that the fuzzy list does not leak an exact flag).
    for (exact.hits[1..]) |hit| try std.testing.expect(!hit.exact);

    var fuzzy = try search(&engine, "growable array", .{ .mode = .bm25, .limit = 50 });
    defer deinitResponse(&engine, &fuzzy);
    // The tuned ranking (capped idf + coverage/routing priors) puts the expected
    // node in the top five for the plan's example query.
    var rank: ?usize = null;
    for (fuzzy.hits, 0..) |hit, i| {
        if (std.mem.eql(u8, node(&engine, hit.node).id, "std.ArrayList")) rank = i;
    }
    try std.testing.expect(rank != null);
    try std.testing.expect(rank.? < 5);

    // The golden-set query adds `u32`, which std.ArrayList does not index, so
    // its coverage is partial; the tuned priors still keep it in the top ten.
    // The acceptance evaluator measures the real top-1/top-5 rates.
    var golden = try search(&engine, "growable array of u32", .{ .mode = .bm25, .limit = 50 });
    defer deinitResponse(&engine, &golden);
    var golden_rank: ?usize = null;
    for (golden.hits, 0..) |hit, i| {
        if (std.mem.eql(u8, node(&engine, hit.node).id, "std.ArrayList")) golden_rank = i;
    }
    try std.testing.expect(golden_rank != null);
    try std.testing.expect(golden_rank.? < 10);
}
