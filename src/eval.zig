//! Golden-set evaluation for zighow search (Phase 2, Task 6).
//!
//! `parseGolden` reads the frozen TSV format from
//! `tests/search-golden.tsv` (`query<TAB>expected-id[,expected-id...]`, `#`
//! comment lines, blank lines ignored). `run` resolves each expected id
//! through `Engine.resolveExact`, issues `engine.search(query, .{ .limit = 5 })`,
//! and records whether a resolved expected node appears in the first hit
//! (top-1) or in the first five hits (top-5). Every expected id must resolve;
//! an unresolvable id is reported and makes the run fail.
//!
//! The program prints one row per query, then a summary, and exits non-zero
//! when top-5 recall < 85%, top-1 precision < 60%, or an expected id does not
//! resolve. It performs no tuning of its own: rankings come from the engine.
//!
//! ```
//! zighow-eval [--artifact PATH] [--golden PATH] [--verbose]
//! ```

const std = @import("std");
const search = @import("search/engine.zig");
const query = @import("search/query.zig");

/// Quality gate from the plan (Task 6 Step 5): raise only after measured
/// improvement, never to paper over a regression.
pub const min_top1: f64 = 0.60;
pub const min_top5: f64 = 0.85;

/// One golden case: the query text and every acceptable expected id.
pub const Golden = struct {
    query: []const u8,
    expected: []const []const u8,
};

/// Aggregate outcome over all cases. Rates are `top1 / cases` and
/// `top5 / cases`; `unresolved_expected` counts cases with at least one
/// expected id that `Engine.resolveExact` could not resolve.
pub const Report = struct {
    cases: u32,
    top1: u32,
    top5: u32,
    unresolved_expected: u32,
};

pub const Error = error{
    /// A data line without the mandatory `query<TAB>expected` separator.
    MissingTab,
    /// A data line whose expected-id field is empty.
    EmptyExpected,
};

pub const Exit = struct {
    /// The run met every threshold.
    pub const success: u8 = 0;
    /// At least one case missed a threshold or an expected id was unresolved.
    pub const failure: u8 = 1;
    /// The invocation itself was wrong.
    pub const usage: u8 = 2;
};

pub const usage =
    \\Usage: zighow-eval [options]
    \\
    \\  --artifact PATH   Knowledge artifact (default: .zig-cache/knowledge.zhg)
    \\  --golden PATH     Golden TSV (default: tests/search-golden.tsv)
    \\  --verbose         Print per-hit scores and unresolved expected ids
    \\  -h, --help        Print this message
    \\
    \\Exits 0 when top-1 >= 60%, top-5 >= 85%, and every expected id resolves.
    \\
;

pub const default_artifact = ".zig-cache/knowledge.zhg";
pub const default_golden = "tests/search-golden.tsv";

/// Parses the frozen golden TSV format. Comment (`#`) and blank lines are
/// ignored; both fields are trimmed of surrounding ASCII whitespace; expected
/// ids are split on `,` and empty entries dropped. Duplicate expected ids in
/// one row are collapsed (first occurrence wins, order preserved). Duplicate
/// query rows are kept as separate cases: the parser never silently drops a
/// case. The returned slices are owned by `allocator`; release with
/// `deinitGolden`.
pub fn parseGolden(allocator: std.mem.Allocator, text: []const u8) ![]Golden {
    var cases = std.ArrayList(Golden).empty;
    errdefer {
        for (cases.items) |case| freeGolden(allocator, case);
        cases.deinit(allocator);
    }

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        // Only leading whitespace is stripped here: trailing whitespace is
        // part of the (possibly empty) expected-id field, which must stay
        // distinguishable from a missing tab.
        if (std.mem.trim(u8, line, " \t\r").len == 0) continue;
        const trimmed = line[leftSpaceLen(line)..];
        if (trimmed[0] == '#') continue;

        const tab = std.mem.indexOfScalar(u8, trimmed, '\t') orelse return Error.MissingTab;
        const query_text = std.mem.trim(u8, trimmed[0..tab], " \t\r");
        const expected_text = std.mem.trim(u8, trimmed[tab + 1 ..], " \t\r");
        if (query_text.len == 0 or expected_text.len == 0) return Error.EmptyExpected;

        var ids = std.ArrayList([]const u8).empty;
        defer ids.deinit(allocator);

        var fields = std.mem.splitScalar(u8, expected_text, ',');
        while (fields.next()) |field| {
            const id = std.mem.trim(u8, field, " \t\r\n");
            if (id.len == 0) continue;
            var duplicate = false;
            for (ids.items) |seen| {
                if (std.mem.eql(u8, seen, id)) {
                    duplicate = true;
                    break;
                }
            }
            if (duplicate) continue;
            try ids.append(allocator, id);
        }
        if (ids.items.len == 0) return Error.EmptyExpected;

        const owned_query = try allocator.dupe(u8, query_text);
        errdefer allocator.free(owned_query);
        const owned_ids = try allocator.alloc([]const u8, ids.items.len);
        errdefer allocator.free(owned_ids);
        // Only the first `owned_count` slots hold duplicated strings; a
        // failure at slot `owned_count` must free exactly those, or the
        // partial row leaks while the row never reaches `cases`.
        var owned_count: usize = 0;
        errdefer {
            for (owned_ids[0..owned_count]) |id| allocator.free(id);
        }
        for (ids.items, 0..) |id, i| {
            owned_ids[i] = try allocator.dupe(u8, id);
            owned_count = i + 1;
        }

        try cases.append(allocator, .{ .query = owned_query, .expected = owned_ids });
    }

    return cases.toOwnedSlice(allocator);
}

/// Number of leading bytes of `line` that are ASCII whitespace.
fn leftSpaceLen(line: []const u8) usize {
    var i: usize = 0;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t' or line[i] == '\r')) : (i += 1) {}
    return i;
}

/// Frees every allocation made by `parseGolden`. Safe with an arena allocator,
/// where the individual frees are no-ops.
pub fn deinitGolden(allocator: std.mem.Allocator, cases: []Golden) void {
    for (cases) |case| freeGolden(allocator, case);
    allocator.free(cases);
}

fn freeGolden(allocator: std.mem.Allocator, case: Golden) void {
    allocator.free(case.query);
    for (case.expected) |id| allocator.free(id);
    allocator.free(case.expected);
}

/// Runs the golden set and prints the table plus summary to stdout.
pub fn run(engine: *search.Engine, cases: []const Golden) !Report {
    var buffer: [8192]u8 = undefined;
    const io = std.Io.Threaded.global_single_threaded.io();
    var stdout: std.Io.File.Writer = .init(.stdout(), io, &buffer);
    defer stdout.interface.flush() catch {};
    return runTo(&stdout.interface, engine, cases, false);
}

/// Same as `run`, but writes to `w` and can include per-hit detail. Kept
/// separate so tests can capture the exact text with a fixed writer.
pub fn runTo(w: *std.Io.Writer, engine: *search.Engine, cases: []const Golden, verbose: bool) !Report {
    var report = Report{ .cases = 0, .top1 = 0, .top5 = 0, .unresolved_expected = 0 };

    try w.writeAll("# query\texpected\tresolved\ttop 5\n");

    for (cases) |case| {
        const resolved = try engine.allocator.alloc(?u32, case.expected.len);
        defer engine.allocator.free(resolved);

        var unresolved = false;
        for (case.expected, 0..) |id, i| {
            resolved[i] = search.resolveExact(engine, id);
            if (resolved[i] == null) unresolved = true;
        }

        var response = try search.search(engine, case.query, .{ .limit = 5 });
        defer search.deinitResponse(engine, &response);

        var rank: ?u32 = null;
        for (response.hits, 0..) |hit, i| {
            for (resolved) |maybe| {
                if (maybe != null and maybe.? == hit.node) {
                    rank = @intCast(i + 1);
                    break;
                }
            }
            if (rank != null) break;
        }

        report.cases += 1;
        if (rank == 1) report.top1 += 1;
        if (rank != null and rank.? <= 5) report.top5 += 1;
        if (unresolved) report.unresolved_expected += 1;

        // query
        try w.writeAll(case.query);
        // expected
        try w.writeAll("\t");
        for (case.expected, 0..) |id, i| {
            if (i != 0) try w.writeAll(",");
            try w.writeAll(id);
        }
        // resolved rank
        try w.writeAll("\t");
        if (rank) |r| {
            try w.print("{d}", .{r});
        } else {
            try w.writeAll("miss");
        }
        // top-5 ids
        try w.writeAll("\t");
        for (response.hits, 0..) |hit, i| {
            if (i != 0) try w.writeAll(",");
            try w.writeAll(search.node(engine, hit.node).id);
        }
        try w.writeAll("\n");

        if (verbose) {
            for (response.hits, 0..) |hit, i| {
                try w.print("# hit {d}: {s} score={d:.4} exact={}\n", .{
                    i + 1,
                    search.node(engine, hit.node).id,
                    hit.score,
                    hit.exact,
                });
            }
            for (case.expected, 0..) |id, i| {
                if (resolved[i] == null) {
                    try w.print("# unresolved expected id: {s}\n", .{id});
                }
            }
        }
    }

    const cases_f: f64 = @floatFromInt(report.cases);
    const top1_rate: f64 = if (report.cases == 0) 0.0 else @as(f64, @floatFromInt(report.top1)) / cases_f;
    const top5_rate: f64 = if (report.cases == 0) 0.0 else @as(f64, @floatFromInt(report.top5)) / cases_f;

    // One blank separator, then the machine-readable summary. Rates are a
    // plain count fraction scaled to 0..1 so the numbers are reproducible
    // (no clock, locale, or unordered iteration).
    try w.writeAll("\n");
    try w.print("cases: {d}\n", .{report.cases});
    try w.print("top-1: {d}/{d} ({d:.1}%)\n", .{ report.top1, report.cases, top1_rate * 100.0 });
    try w.print("top-5: {d}/{d} ({d:.1}%)\n", .{ report.top5, report.cases, top5_rate * 100.0 });
    try w.print("unresolved expected: {d}\n", .{report.unresolved_expected});

    const pass_top1 = report.cases != 0 and top1_rate >= min_top1;
    const pass_top5 = report.cases != 0 and top5_rate >= min_top5;
    const pass_unresolved = report.unresolved_expected == 0;
    try w.print("thresholds: top-1 >= {d:.1}% {s}, top-5 >= {d:.1}% {s}, unresolved = 0 {s}\n", .{
        min_top1 * 100.0,
        if (pass_top1) "pass" else "FAIL",
        min_top5 * 100.0,
        if (pass_top5) "pass" else "FAIL",
        if (pass_unresolved) "pass" else "FAIL",
    });
    try w.print("verdict: {s}\n", .{if (pass_top1 and pass_top5 and pass_unresolved) "PASS" else "FAIL"});

    return report;
}

/// True when `report` satisfies every quality gate.
pub fn passes(report: Report) bool {
    if (report.cases == 0) return false;
    const cases_f: f64 = @floatFromInt(report.cases);
    const top1_rate: f64 = @as(f64, @floatFromInt(report.top1)) / cases_f;
    const top5_rate: f64 = @as(f64, @floatFromInt(report.top5)) / cases_f;
    return top1_rate >= min_top1 and top5_rate >= min_top5 and report.unresolved_expected == 0;
}

const Options = struct {
    artifact: []const u8 = default_artifact,
    golden: []const u8 = default_golden,
    verbose: bool = false,
};

fn parseArgs(args: []const []const u8) !Options {
    var options = Options{};
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--artifact") or std.mem.eql(u8, arg, "--golden")) {
            if (i + 1 >= args.len) return error.MissingValue;
            i += 1;
            if (std.mem.eql(u8, arg, "--artifact")) {
                options.artifact = args[i];
            } else {
                options.golden = args[i];
            }
        } else if (std.mem.eql(u8, arg, "--verbose")) {
            options.verbose = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            return error.HelpRequested;
        } else if (std.mem.eql(u8, arg, "--")) {
            continue;
        } else {
            return error.UnknownOption;
        }
    }
    return options;
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    const args = if (argv.len > 1) argv[1..] else argv[0..0];

    const options = parseArgs(args) catch |err| switch (err) {
        error.HelpRequested => {
            try std.Io.File.stdout().writeStreamingAll(init.io, usage);
            std.process.exit(Exit.success);
        },
        else => {
            try std.Io.File.stderr().writeStreamingAll(init.io, usage);
            std.process.exit(Exit.usage);
        },
    };

    const artifact_bytes = std.Io.Dir.cwd().readFileAlloc(init.io, options.artifact, arena, .unlimited) catch |err| {
        std.log.err("zighow-eval: cannot read artifact '{s}': {s}", .{ options.artifact, @errorName(err) });
        std.process.exit(Exit.failure);
    };
    var engine = try search.init(arena, artifact_bytes);
    defer search.deinit(&engine);

    const golden_text = std.Io.Dir.cwd().readFileAlloc(init.io, options.golden, arena, .limited(1 << 20)) catch |err| {
        std.log.err("zighow-eval: cannot read golden set '{s}': {s}", .{ options.golden, @errorName(err) });
        std.process.exit(Exit.failure);
    };
    const cases = try parseGolden(arena, golden_text);

    var buffer: [8192]u8 = undefined;
    var stdout: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const report = try runTo(&stdout.interface, &engine, cases, options.verbose);
    try stdout.interface.flush();

    std.process.exit(if (passes(report)) Exit.success else Exit.failure);
}

// ---------------------------------------------------------------------------
// Tests (`-Dtest-filter=search_eval`).
// ---------------------------------------------------------------------------

const sample_golden =
    "# comment line, not a case\n" ++
    "\n" ++
    "std.ArrayList\tstd.ArrayList\n" ++
    "growable array\t std.ArrayList , std.ArrayListUnmanaged , std.ArrayList\n" ++
    "unknown id\tconcept:does-not-exist\n" ++
    "try\tlang:try\n";

test "search_eval parses comments, blanks, multi-id rows, and duplicates" {
    const cases = try parseGolden(std.testing.allocator, sample_golden);
    defer deinitGolden(std.testing.allocator, cases);

    // Four data lines: the comment and the blank line are skipped.
    try std.testing.expectEqual(@as(usize, 4), cases.len);
    try std.testing.expectEqualStrings("std.ArrayList", cases[0].query);
    try std.testing.expectEqual(@as(usize, 1), cases[0].expected.len);
    try std.testing.expectEqualStrings("std.ArrayList", cases[0].expected[0]);

    // Surrounding whitespace is trimmed and the repeated id is collapsed.
    try std.testing.expectEqualStrings("growable array", cases[1].query);
    try std.testing.expectEqual(@as(usize, 2), cases[1].expected.len);
    try std.testing.expectEqualStrings("std.ArrayList", cases[1].expected[0]);
    try std.testing.expectEqualStrings("std.ArrayListUnmanaged", cases[1].expected[1]);

    // An expected id is data, even when it will not resolve.
    try std.testing.expectEqualStrings("unknown id", cases[2].query);
    try std.testing.expectEqualStrings("concept:does-not-exist", cases[2].expected[0]);

    // Duplicate query rows are kept as separate cases.
    try std.testing.expectEqualStrings("try", cases[3].query);
    try std.testing.expectEqualStrings("lang:try", cases[3].expected[0]);
}

test "search_eval rejects malformed golden lines" {
    try std.testing.expectError(Error.MissingTab, parseGolden(std.testing.allocator, "std.ArrayList\n"));
    try std.testing.expectError(Error.EmptyExpected, parseGolden(std.testing.allocator, "query\t\n"));
    // Leading whitespace is stripped before the separator, so a leading tab
    // is not a separator either.
    try std.testing.expectError(Error.MissingTab, parseGolden(std.testing.allocator, "\tstd.ArrayList\n"));
    // A row whose expected field is only whitespace is rejected as empty.
    try std.testing.expectError(Error.EmptyExpected, parseGolden(std.testing.allocator, "query\t  \n"));
    // Empty input is an empty (not erroring) case list.
    const empty = try parseGolden(std.testing.allocator, "# only comments\n\n");
    defer deinitGolden(std.testing.allocator, empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
}

fn parseGoldenOomProbe(allocator: std.mem.Allocator) !void {
    // Two rows and three ids: the second row exercises a mid-row `dupe`
    // failure after `owned_ids` already holds a copied string.
    const cases = try parseGolden(allocator, "alpha\tid:a,id:b,id:c\nbeta\tid:d,id:e\n");
    deinitGolden(allocator, cases);
}

test "search_eval parseGolden frees every allocation when an allocation fails" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, parseGoldenOomProbe, .{});
}

test "search_eval runs the real golden set deterministically" {
    const artifact_bytes = std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        default_artifact,
        std.testing.allocator,
        .unlimited,
    ) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer std.testing.allocator.free(artifact_bytes);

    var engine = try search.init(std.testing.allocator, artifact_bytes);
    defer search.deinit(&engine);

    const golden_text = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        default_golden,
        std.testing.allocator,
        .limited(1 << 20),
    );
    defer std.testing.allocator.free(golden_text);

    const cases = try parseGolden(std.testing.allocator, golden_text);
    defer deinitGolden(std.testing.allocator, cases);

    var buf_a: [128 * 1024]u8 = undefined;
    var a = std.Io.Writer.fixed(&buf_a);
    const first = try runTo(&a, &engine, cases, false);

    var buf_b: [128 * 1024]u8 = undefined;
    var b = std.Io.Writer.fixed(&buf_b);
    const second = try runTo(&b, &engine, cases, false);

    // Deterministic ordering: same cases, same ranks, byte-identical output.
    try std.testing.expectEqual(first.cases, second.cases);
    try std.testing.expectEqual(first.top1, second.top1);
    try std.testing.expectEqual(first.top5, second.top5);
    try std.testing.expectEqual(first.unresolved_expected, second.unresolved_expected);
    try std.testing.expectEqualStrings(a.buffered(), b.buffered());

    // Every delivered expected id must resolve against the real artifact. The
    // row count is the golden set's business, not the harness's, so only a
    // lower bound is pinned here.
    try std.testing.expect(first.cases >= 40);
    try std.testing.expectEqual(@as(u32, 0), first.unresolved_expected);
    try std.testing.expect(first.top1 <= first.cases);
    try std.testing.expect(first.top5 <= first.cases);
    try std.testing.expect(first.top1 <= first.top5);
    try std.testing.expect(std.mem.indexOf(u8, a.buffered(), "unresolved expected: 0\n") != null);
}

test "search_eval run prints a subset and returns matching counts" {
    const artifact_bytes = std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        default_artifact,
        std.testing.allocator,
        .unlimited,
    ) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
    defer std.testing.allocator.free(artifact_bytes);

    var engine = try search.init(std.testing.allocator, artifact_bytes);
    defer search.deinit(&engine);

    const cases = try parseGolden(std.testing.allocator, "std.ArrayList\tstd.ArrayList\ntry\tlang:try\n");
    defer deinitGolden(std.testing.allocator, cases);

    const report = try run(&engine, cases);
    try std.testing.expectEqual(@as(u32, 2), report.cases);
    try std.testing.expectEqual(@as(u32, 0), report.unresolved_expected);
    try std.testing.expect(report.top1 <= report.cases);
    try std.testing.expect(report.top5 <= report.cases);

    // The same tiny set through the capturing writer yields the same numbers.
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    const captured = try runTo(&w, &engine, cases, true);
    try std.testing.expectEqual(report.cases, captured.cases);
    try std.testing.expectEqual(report.top1, captured.top1);
    try std.testing.expectEqual(report.top5, captured.top5);
    try std.testing.expect(std.mem.indexOf(u8, w.buffered(), "verdict: ") != null);
}
