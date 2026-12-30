//! Assembly of the complete knowledge graph from the pinned corpus.
//!
//! `assemble` is the single entry point that turns a verified corpus into
//! the typed graph: language-reference sections, the PEG grammar and its
//! productions, every `<pre>` block and `///` doc-comment example, builtin
//! types, stdlib modules and symbols with export aliases and reference
//! edges, extracted guidance sentences, and the curated concept table.
//!
//! The assembly order is fixed so the output is deterministic: sections,
//! grammar, language examples, builtins, stdlib modules and symbols,
//! guidance, concepts. Node ids follow the plan's rulings: sections are
//! `lang:<heading-id>`, symbols are their source-relative module path plus
//! container path plus name, examples are `example:<owner-id>:<ordinal>`,
//! builtins are `builtin:<name>`, guidance is `guidance:<heading-id>:<ordinal>`,
//! and concepts are `concept:<name>`.
//!
//! Stdlib identity rulings this module implements:
//! - A whole-file re-export declaration (`pub const X = @import("dir/X.zig");`
//!   whose canonical id equals the imported file's module path) *is* that
//!   module: it gets no separate symbol node, its docs become the module
//!   body, and its doc examples are owned by the module.
//! - A std.zig member re-export declaration (`pub const X = base.Member;`
//!   whose export entry resolves elsewhere) gets no symbol node; its export
//!   alias attaches to the canonical target node, and names in std.zig
//!   signatures still resolve through it.
//! - Reference edges (`calls`, `uses_type`, `returns`, `references`) are
//!   approximate and only added for resolvable targets: primitives and
//!   `@` builtins, unique same-file top-level names, and `std.*` export
//!   aliases. Everything else is counted in `stats.unresolved`, never
//!   silently dropped.

const std = @import("std");
const graph = @import("graph.zig");
// Named module import (provided by build.zig); see langref.zig for why
// `corpus` is imported by name instead of by relative path.
const corpus = @import("corpus");
const langref = @import("langref.zig");
const grammar_mod = @import("grammar.zig");
const zigscan_ast = @import("zigscan/ast.zig");
const zigscan_modules = @import("zigscan/modules.zig");
const builtins = @import("builtins.zig");
const guidance_mod = @import("guidance.zig");
const concepts_mod = @import("concepts.zig");

/// Counters for one assembly run. `declarations` counts every AST
/// declaration the scan saw (the census total); declarations absorbed into
/// module nodes or skipped as duplicate ids are still counted here and
/// surfaced through diagnostics.
pub const BuildStats = struct {
    nodes: usize,
    edges: usize,
    declarations: usize,
    examples: usize,
    exclusions: usize,
    unresolved: usize,
};

/// A non-fatal assembly observation. `message` is always owned; `path` and
/// `line` locate it in the corpus when they exist.
pub const Diagnostic = struct {
    message: []const u8,
    path: ?[]const u8 = null,
    line: ?usize = null,
};

/// One complete assembly: the graph plus the extracted inputs it was built
/// from, so callers can inspect provenance without re-parsing.
pub const Assembly = struct {
    allocator: std.mem.Allocator,
    graph: graph.Graph,
    language: langref.LanguageReference,
    productions: []grammar_mod.Production,
    stats: BuildStats,
    diagnostics: []Diagnostic,

    pub fn deinit(self: *Assembly) void {
        self.graph.deinit();
        var language = self.language;
        language.deinit();
        grammar_mod.free(self.allocator, self.productions);
        for (self.diagnostics) |d| {
            self.allocator.free(d.message);
            if (d.path) |p| self.allocator.free(p);
        }
        self.allocator.free(self.diagnostics);
        self.* = undefined;
    }
};

/// Assembles the complete graph from a corpus. The corpus is verified
/// first: a truncated or drifted corpus aborts before any node is minted.
pub fn assemble(allocator: std.mem.Allocator, source: *const corpus.Corpus) !Assembly {
    try source.verify();

    var language = try langref.extract(allocator, source.langref_html);
    errdefer language.deinit();
    langref.classifyExamples(allocator, language.examples);

    var productions: []grammar_mod.Production = &.{};
    if (language.grammar_text.len != 0) {
        productions = try grammar_mod.parse(allocator, language.grammar_text);
    }
    errdefer if (productions.len != 0) grammar_mod.free(allocator, productions);

    var g = graph.Graph.init(allocator);
    errdefer g.deinit();
    var diags = std.ArrayList(Diagnostic).empty;
    errdefer {
        for (diags.items) |d| freeDiagnostic(allocator, d);
        diags.deinit(allocator);
    }

    const langref_entry = corpus.manifestEntry(source.manifest, corpus.langref_path).?;
    if (language.grammar_text.len == 0) {
        try appendOwnedDiag(allocator, &diags, "the language reference has no grammar block", "langref.html", null);
    }

    try addSections(&g, &language, langref_entry.url);
    const grammar_idxs = try addGrammar(&g, productions, &diags, langref_entry.url);
    defer g.allocator.free(grammar_idxs);
    try addLanguageExamples(&g, &language, grammar_idxs, productions, langref_entry.url);
    _ = try builtins.mintPrimitives(&g);
    const at_builtins = try builtins.findAtBuiltins(allocator, &language);
    defer {
        for (at_builtins) |s| allocator.free(s);
        allocator.free(at_builtins);
    }
    _ = try builtins.mintAtBuiltins(&g, at_builtins);

    const stdlib_result = try addStdlib(allocator, source, &g, &diags);

    const found = try guidance_mod.findSentences(allocator, &language);
    defer allocator.free(found);
    _ = try guidance_mod.mint(&g, &language, found);

    const zon_text = try readConceptTable(allocator);
    defer allocator.free(zon_text);
    var parsed = try concepts_mod.parseFile(allocator, zon_text);
    defer parsed.deinit();
    _ = try concepts_mod.mint(&g, parsed.value.concepts);

    const owned_diags = try diags.toOwnedSlice(allocator);
    return .{
        .allocator = allocator,
        .graph = g,
        .language = language,
        .productions = productions,
        .stats = .{
            .nodes = g.nodes.items.len,
            .edges = g.edges.items.len,
            .declarations = stdlib_result.declarations,
            .examples = countKind(&g, .example),
            .exclusions = stdlib_result.exclusions,
            .unresolved = stdlib_result.unresolved,
        },
        .diagnostics = owned_diags,
    };
}

fn readConceptTable(allocator: std.mem.Allocator) ![]const u8 {
    const io = std.Io.Threaded.global_single_threaded.io();
    return std.Io.Dir.cwd().readFileAlloc(io, concepts_mod.knowledge_path, allocator, .limited(64 * 1024));
}

fn countKind(g: *const graph.Graph, kind: graph.NodeKind) usize {
    var n: usize = 0;
    for (g.nodes.items) |node| {
        if (node.kind == kind) n += 1;
    }
    return n;
}

fn freeDiagnostic(allocator: std.mem.Allocator, d: Diagnostic) void {
    allocator.free(d.message);
    if (d.path) |p| allocator.free(p);
}

fn appendOwnedDiag(
    allocator: std.mem.Allocator,
    diags: *std.ArrayList(Diagnostic),
    message: []const u8,
    path: ?[]const u8,
    line: ?usize,
) !void {
    const msg = try allocator.dupe(u8, message);
    errdefer allocator.free(msg);
    const path_copy = if (path) |p| try allocator.dupe(u8, p) else null;
    errdefer if (path_copy) |p| allocator.free(p);
    try diags.append(allocator, .{ .message = msg, .path = path_copy, .line = line });
}

// ---------------------------------------------------------------------------
// Language reference: sections, grammar, examples.
// ---------------------------------------------------------------------------

fn addSections(g: *graph.Graph, language: *const langref.LanguageReference, source_url: []const u8) !void {
    var idxs = try g.allocator.alloc(u32, language.sections.len);
    defer g.allocator.free(idxs);
    for (language.sections, 0..) |section, i| {
        const id = try std.fmt.allocPrint(g.allocator, "lang:{s}", .{section.id});
        defer g.allocator.free(id);
        idxs[i] = try g.addNode(.{
            .id = id,
            .kind = .section,
            .title = section.title,
            .summary = firstSentence(section.body),
            .body = section.body,
            .source_url = source_url,
            .source_path = "langref.html",
            .source_line = @intCast(section.source_line),
            .provenance = "docs",
        });
    }
    for (language.sections, 0..) |section, i| {
        for (section.children) |child| {
            try g.addEdge(idxs[i], idxs[@intCast(child)], .contains, 1.0, "heading-hierarchy");
        }
    }
}

/// Mints one node per production (`grammar:<name>`) and one `grammar_ref`
/// edge per reference. Unresolvable references are diagnosed, never silent.
/// Returns the node ids parallel to `productions`.
fn addGrammar(
    g: *graph.Graph,
    productions: []const grammar_mod.Production,
    diags: *std.ArrayList(Diagnostic),
    source_url: []const u8,
) ![]u32 {
    var idxs = try g.allocator.alloc(u32, productions.len);
    errdefer g.allocator.free(idxs);
    var name_to_idx = std.StringHashMap(u32).init(g.allocator);
    defer name_to_idx.deinit();

    for (productions, 0..) |prod, i| {
        const id = try std.fmt.allocPrint(g.allocator, "grammar:{s}", .{prod.name});
        defer g.allocator.free(id);
        idxs[i] = try g.addNode(.{
            .id = id,
            .kind = .grammar,
            .title = prod.name,
            .body = prod.text,
            .source_url = source_url,
            .source_path = "langref.html",
            .provenance = "docs",
        });
        try name_to_idx.put(prod.name, idxs[i]);
    }
    for (productions, 0..) |prod, i| {
        for (prod.refs) |ref| {
            const dst = name_to_idx.get(ref) orelse {
                const message = try std.fmt.allocPrint(
                    g.allocator,
                    "grammar reference '{s}' in production '{s}' has no production",
                    .{ ref, prod.name },
                );
                defer g.allocator.free(message);
                try appendOwnedDiag(g.allocator, diags, message, "langref.html", null);
                continue;
            };
            try g.addEdge(idxs[i], dst, .grammar_ref, 1.0, ref);
        }
    }
    return idxs;
}

/// Mints one example node per `<pre>` block of the reference
/// (`example:lang:<heading-id>:<ordinal>`), owned by its section, with the
/// mirrored `documents` edge, plus a `grammar_example` edge for every
/// production name the code cites.
fn addLanguageExamples(
    g: *graph.Graph,
    language: *const langref.LanguageReference,
    grammar_idxs: []const u32,
    productions: []const grammar_mod.Production,
    source_url: []const u8,
) !void {
    var prod_name_to_idx = std.StringHashMap(u32).init(g.allocator);
    defer prod_name_to_idx.deinit();
    for (productions, 0..) |prod, i| {
        try prod_name_to_idx.put(prod.name, grammar_idxs[i]);
    }

    for (language.sections) |section| {
        const section_lang_id = try std.fmt.allocPrint(g.allocator, "lang:{s}", .{section.id});
        defer g.allocator.free(section_lang_id);
        const section_idx = g.byId(section_lang_id).?;
        for (section.example_ids) |ordinal| {
            const example = language.examples[ordinal];
            const ex_id = try std.fmt.allocPrint(
                g.allocator,
                "example:{s}:{d}",
                .{ section_lang_id, example.ordinal },
            );
            defer g.allocator.free(ex_id);
            const default_title = try std.fmt.allocPrint(g.allocator, "example {d}", .{example.ordinal});
            defer g.allocator.free(default_title);
            const ex_idx = try g.addNode(.{
                .id = ex_id,
                .kind = .example,
                .title = if (example.caption.len != 0) example.caption else default_title,
                .body = example.code,
                .source_url = source_url,
                .source_path = "langref.html",
                .source_line = @intCast(example.source_line),
                .provenance = "docs",
            });
            try g.addEdge(ex_idx, section_idx, .example_of, 1.0, "");
            try g.addEdge(section_idx, ex_idx, .documents, 1.0, "");

            // grammar_example: every production name the code cites.
            var cited = std.StringHashMap(void).init(g.allocator);
            defer cited.deinit();
            var i: usize = 0;
            while (i < example.code.len) {
                const token = nextIdentifier(example.code, &i) orelse continue;
                if (cited.contains(token)) continue;
                try cited.put(token, {});
                const grammar_idx = prod_name_to_idx.get(token) orelse continue;
                g.addEdge(ex_idx, grammar_idx, .grammar_example, 1.0, token) catch |err| switch (err) {
                    // The same example may cite a production repeatedly;
                    // one edge per (example, production) is the intent.
                    error.DuplicateEdge => continue,
                    else => return err,
                };
            }
        }
    }
}

/// The identifier at or after `i` (skipping strings and comments), or
/// `null` at end of text. `i` advances past the token.
fn nextIdentifier(text: []const u8, i: *usize) ?[]const u8 {
    while (i.* < text.len) {
        const c = text[i.*];
        if (isIdentifierStart(c)) {
            const start = i.*;
            i.* += 1;
            while (i.* < text.len and isIdentifierByte(text[i.*])) i.* += 1;
            return text[start..i.*];
        }
        if (c == '"' or c == '\'') {
            i.* = skipQuoted(text, i.*);
            continue;
        }
        if (c == '/' and i.* + 1 < text.len and text[i.* + 1] == '/') {
            while (i.* < text.len and text[i.*] != '\n') i.* += 1;
            continue;
        }
        if (c == '#') {
            while (i.* < text.len and text[i.*] != '\n') i.* += 1;
            continue;
        }
        i.* += 1;
    }
    return null;
}

fn skipQuoted(text: []const u8, start: usize) usize {
    const quote = text[start];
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

fn isIdentifierStart(c: u8) bool {
    return (c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or c == '_';
}

fn isIdentifierByte(c: u8) bool {
    return isIdentifierStart(c) or (c >= '0' and c <= '9');
}

/// The first sentence of `text`, for section summaries; `null` when empty.
fn firstSentence(text: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\n\r");
    if (trimmed.len == 0) return null;
    var i: usize = 0;
    while (i < trimmed.len) : (i += 1) {
        const c = trimmed[i];
        if (c != '.' and c != '!' and c != '?') continue;
        const next = i + 1;
        if (next < trimmed.len and trimmed[next] != ' ') continue;
        return std.mem.trimEnd(u8, trimmed[0..next], " \t");
    }
    return std.mem.trimEnd(u8, trimmed, " \t\n\r");
}

// ---------------------------------------------------------------------------
// Stdlib: modules, symbols, aliases, doc examples, reference edges.
// ---------------------------------------------------------------------------

const StdlibResult = struct {
    declarations: usize,
    exclusions: usize,
    unresolved: usize,
};

/// Per-file bookkeeping the reference pass needs after the scan results die.
const FileRecord = struct {
    start: u32,
    end: u32,
    /// Unique top-level name → node index; keys are owned.
    names: std.StringHashMap(u32),
    /// std.zig alias declaration name → canonical target path; keys owned,
    /// values borrowed from the export map (stable while it lives).
    alias_targets: std.StringHashMap([]const u8),

    fn free(self: *FileRecord, allocator: std.mem.Allocator) void {
        var name_it = self.names.keyIterator();
        while (name_it.next()) |key| allocator.free(key.*);
        self.names.deinit();
        var alias_it = self.alias_targets.keyIterator();
        while (alias_it.next()) |key| allocator.free(key.*);
        self.alias_targets.deinit();
    }
};

/// A top-level declaration's graph identity, recorded during the walk:
/// `node_idx` is null for declarations that got no node (skipped std.zig
/// member re-exports, duplicate ids).
const RootNode = struct {
    name: []const u8,
    node_idx: ?u32,
};

/// A doc example captured for a declaration whose node does not exist (a
/// skipped std.zig member re-export). The code is owned; the example node
/// and its edges are minted after every node exists, under the target's
/// one per-owner ordinal sequence, so own and deferred examples of one
/// owner can never collide. `source_file` and `target_path` borrow stable
/// storage (the sorted file list and the export map).
const PendingExample = struct {
    target_path: []const u8,
    source_file: []const u8,
    code: []const u8,
    line: usize,
};

/// Docs of a whole-file re-export declaration, absorbed into its module.
const AbsorbedDoc = struct {
    target_mpath: []const u8,
    docs: []const u8,
};

const StdlibCtx = struct {
    allocator: std.mem.Allocator,
    g: *graph.Graph,
    exports: *const zigscan_modules.ExportMap,
    /// Canonical source path → the export aliases of that path (borrowed).
    alias_map: *const std.StringHashMap(std.ArrayList([]const u8)),
    /// Module paths parallel to the sorted file list (borrowed entries).
    module_paths: *const std.ArrayList(?[]const u8),
    /// Tar member path → file index (borrowed keys).
    file_path_index: *const std.StringHashMap(usize),
    /// Node id → next per-owner doc-example ordinal; the one sequence
    /// covering examples minted during the walk and pending ones alike.
    owner_ordinals: *std.AutoHashMap(u32, u32),
    pending_examples: *std.ArrayList(PendingExample),
    diags: *std.ArrayList(Diagnostic),
};

/// One file's mutable walk state.
const FilePass = struct {
    file: corpus.TarFile,
    scan: *const zigscan_ast.ScanResult,
    mpath: []const u8,
    module_node_idx: u32,
    is_std_root: bool,
    /// Byte offsets at which each 0-based line starts.
    line_starts: []const usize,
    root_nodes: *std.ArrayList(RootNode),
    rec: *FileRecord,
};

fn addStdlib(
    allocator: std.mem.Allocator,
    source: *const corpus.Corpus,
    g: *graph.Graph,
    diags: *std.ArrayList(Diagnostic),
) !StdlibResult {
    var result = StdlibResult{ .declarations = 0, .exclusions = 0, .unresolved = 0 };

    const files = try corpus.listStdTar(source.std_tar, allocator);
    defer {
        corpus.freeTarFiles(allocator, files);
        allocator.free(files);
    }
    // Deterministic order: the archive order is not contractual.
    std.mem.sort(corpus.TarFile, files, {}, tarFileLess);

    var exports = try zigscan_modules.build(allocator, files);
    defer exports.deinit();
    for (exports.unresolved) |u| {
        try appendOwnedDiag(allocator, diags, u.message, zigscan_modules.std_root_path, u.line);
    }
    for (exports.collisions) |c| {
        try appendOwnedDiag(allocator, diags, c.message, zigscan_modules.std_root_path, c.line);
    }

    // Alias map: canonical source path → the export aliases of that path.
    // Entries are sorted by alias, so each list is deterministic.
    var alias_map = std.StringHashMap(std.ArrayList([]const u8)).init(allocator);
    defer {
        var it = alias_map.valueIterator();
        while (it.next()) |list| list.deinit(allocator);
        alias_map.deinit();
    }
    for (exports.entries) |entry| {
        const gop = try alias_map.getOrPut(entry.source_path);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        try gop.value_ptr.append(allocator, entry.alias);
    }

    var file_path_index = std.StringHashMap(usize).init(allocator);
    defer file_path_index.deinit();
    for (files, 0..) |file, i| {
        try file_path_index.put(file.path, i);
    }

    // Module paths, one per file (parallel to `files`).
    var module_paths = std.ArrayList(?[]const u8).empty;
    errdefer {
        for (module_paths.items) |p| {
            if (p) |owned| allocator.free(owned);
        }
        module_paths.deinit(allocator);
    }
    for (files) |file| {
        const mpath = try zigscan_modules.modulePathOf(allocator, file.path);
        try module_paths.append(allocator, mpath);
    }

    // Scan every file once; the results stay alive through the symbol pass
    // because every text slice in them aliases the scan's source buffer.
    var scans = std.ArrayList(zigscan_ast.ScanResult).empty;
    errdefer {
        for (scans.items) |*s| s.deinit();
        scans.deinit(allocator);
    }
    for (files) |file| {
        const scan = try zigscan_ast.scanSource(allocator, file.data, file.path);
        try scans.append(allocator, scan);
        result.declarations += zigscan_ast.countDecls(scan.decls).total;
        result.exclusions += scan.exclusions.len;
        for (scan.diagnostics) |d| {
            try appendOwnedDiag(allocator, diags, d.message, file.path, d.line);
        }
    }

    // Whole-file re-export declarations whose canonical id equals the
    // imported file's module path: they are absorbed into that module.
    var absorbed = std.ArrayList(AbsorbedDoc).empty;
    errdefer absorbed.deinit(allocator);
    for (files, 0..) |file, fi| {
        if (scans.items[fi].errors != 0) continue;
        const mpath = module_paths.items[fi] orelse continue;
        for (scans.items[fi].decls) |decl| {
            const target_mpath = absorbedTargetOf(
                allocator,
                &file_path_index,
                &module_paths,
                file,
                mpath,
                decl,
            ) orelse continue;
            if (decl.docs.len != 0) {
                try absorbed.append(allocator, .{ .target_mpath = target_mpath, .docs = decl.docs });
            }
        }
    }

    // Module nodes, one per file, with absorbed re-export docs as body.
    var module_idx_map = std.StringHashMap(u32).init(allocator);
    defer module_idx_map.deinit();
    for (files, 0..) |file, fi| {
        const mpath = module_paths.items[fi] orelse {
            const message = try std.fmt.allocPrint(
                allocator,
                "module path cannot be derived from '{s}'",
                .{file.path},
            );
            defer allocator.free(message);
            try appendOwnedDiag(allocator, diags, message, file.path, null);
            continue;
        };
        var body: ?[]const u8 = null;
        var buf = std.ArrayList(u8).empty;
        defer buf.deinit(allocator);
        var have_body = false;
        for (absorbed.items) |item| {
            if (!std.mem.eql(u8, item.target_mpath, mpath)) continue;
            if (have_body) try buf.appendSlice(allocator, "\n\n");
            try buf.appendSlice(allocator, item.docs);
            have_body = true;
        }
        if (have_body) body = try buf.toOwnedSlice(allocator);
        // The graph deep-copies the body; this owned copy dies with the
        // loop iteration.
        defer if (body) |b| allocator.free(b);
        const idx = try g.addNode(.{
            .id = mpath,
            .kind = .module,
            .title = fileStem(file.path),
            .body = body,
            .source_path = file.path,
            .source_line = 1,
        });
        try module_idx_map.put(mpath, idx);
    }

    // Symbol pass: one node per declaration (minus absorbed re-exports and
    // std.zig member re-exports), with membership, aliases, and doc examples.
    var owner_ordinals = std.AutoHashMap(u32, u32).init(allocator);
    defer owner_ordinals.deinit();
    var pending_examples = std.ArrayList(PendingExample).empty;
    errdefer {
        for (pending_examples.items) |pe| allocator.free(pe.code);
        pending_examples.deinit(allocator);
    }
    var file_records = std.ArrayList(FileRecord).empty;
    errdefer {
        for (file_records.items) |*rec| rec.free(allocator);
        file_records.deinit(allocator);
    }

    var ctx = StdlibCtx{
        .allocator = allocator,
        .g = g,
        .exports = &exports,
        .alias_map = &alias_map,
        .module_paths = &module_paths,
        .file_path_index = &file_path_index,
        .owner_ordinals = &owner_ordinals,
        .pending_examples = &pending_examples,
        .diags = diags,
    };

    for (files, 0..) |file, fi| {
        const scan = &scans.items[fi];
        const mpath = module_paths.items[fi] orelse {
            try file_records.append(allocator, emptyRecord(allocator));
            continue;
        };
        if (scan.errors != 0) {
            try file_records.append(allocator, emptyRecord(allocator));
            continue;
        }
        const module_node_idx = module_idx_map.get(mpath).?;
        const is_std_root = std.mem.eql(u8, file.path, zigscan_modules.std_root_path);

        var line_starts = std.ArrayList(usize).empty;
        defer line_starts.deinit(allocator);
        try line_starts.append(allocator, 0);
        for (scan.source, 0..) |byte, i| {
            if (byte == '\n') try line_starts.append(allocator, i + 1);
        }

        var name_counts = std.StringHashMap(u32).init(allocator);
        defer name_counts.deinit();
        for (scan.decls) |decl| {
            const gop = try name_counts.getOrPut(decl.name);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += 1;
        }

        const rec = FileRecord{
            .start = @intCast(g.nodes.items.len),
            .end = undefined,
            .names = std.StringHashMap(u32).init(allocator),
            .alias_targets = std.StringHashMap([]const u8).init(allocator),
        };
        // The record joins `file_records` before anything fills it, so its
        // errdefer owns every key and map below, including on failures.
        // (An inited `StringHashMap` allocates nothing until first put.)
        try file_records.append(allocator, rec);
        const rec_ptr = &file_records.items[file_records.items.len - 1];

        var root_nodes = std.ArrayList(RootNode).empty;
        defer root_nodes.deinit(allocator);
        var fp = FilePass{
            .file = file,
            .scan = scan,
            .mpath = mpath,
            .module_node_idx = module_node_idx,
            .is_std_root = is_std_root,
            .line_starts = line_starts.items,
            .root_nodes = &root_nodes,
            .rec = rec_ptr,
        };
        for (scan.decls) |decl| {
            try addDecl(&ctx, &fp, decl, null);
        }
        rec_ptr.end = @intCast(g.nodes.items.len);

        // Index unique top-level names for the reference pass.
        for (root_nodes.items) |rn| {
            if ((name_counts.get(rn.name) orelse 0) != 1) continue;
            const idx = rn.node_idx orelse continue;
            const key = try allocator.dupe(u8, rn.name);
            rec_ptr.names.put(key, idx) catch |err| {
                allocator.free(key);
                return err;
            };
        }
    }

    // Mint pending doc-example nodes now that every node exists: the owner
    // resolves through the graph, and the one per-owner ordinal sequence
    // covers examples minted during the walk and these alike.
    for (pending_examples.items) |pe| {
        const dst = g.byId(pe.target_path) orelse {
            const message = try std.fmt.allocPrint(
                allocator,
                "doc example owner '{s}' does not resolve",
                .{pe.target_path},
            );
            defer allocator.free(message);
            try appendOwnedDiag(allocator, diags, message, null, null);
            continue;
        };
        const gop = try owner_ordinals.getOrPut(dst);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        const ordinal = gop.value_ptr.*;
        gop.value_ptr.* += 1;
        const ex_id = try std.fmt.allocPrint(
            allocator,
            "example:{s}:{d}",
            .{ pe.target_path, ordinal },
        );
        defer allocator.free(ex_id);
        const ex_idx = try g.addNode(.{
            .id = ex_id,
            .kind = .example,
            .title = blockTitle(pe.code),
            .body = pe.code,
            .source_path = pe.source_file,
            .source_line = @intCast(pe.line),
        });
        try g.addEdge(ex_idx, dst, .example_of, 1.0, "");
        try g.addEdge(dst, ex_idx, .documents, 1.0, "");
    }

    // Reference pass: approximate edges for resolvable targets only.
    var unresolved_names = std.StringHashMap(void).init(allocator);
    defer unresolved_names.deinit();
    try referencePass(&ctx, files, file_records.items, &unresolved_names);
    result.unresolved = unresolved_names.count();

    // Owned intermediate state dies here; the graph owns everything else.
    absorbed.deinit(allocator);
    for (module_paths.items) |p| {
        if (p) |owned| allocator.free(owned);
    }
    module_paths.deinit(allocator);
    for (scans.items) |*s| s.deinit();
    scans.deinit(allocator);
    for (file_records.items) |*rec| rec.free(allocator);
    file_records.deinit(allocator);
    for (pending_examples.items) |pe| allocator.free(pe.code);
    pending_examples.deinit(allocator);
    return result;
}

fn tarFileLess(_: void, a: corpus.TarFile, b: corpus.TarFile) bool {
    return std.mem.order(u8, a.path, b.path) == .lt;
}

fn emptyRecord(allocator: std.mem.Allocator) FileRecord {
    return .{
        .start = 0,
        .end = 0,
        .names = std.StringHashMap(u32).init(allocator),
        .alias_targets = std.StringHashMap([]const u8).init(allocator),
    };
}

/// `mpath.container_path.name` with an empty container path omitted.
fn joinId(allocator: std.mem.Allocator, mpath: []const u8, container_path: []const u8, name: []const u8) ![]const u8 {
    if (container_path.len == 0) {
        return std.fmt.allocPrint(allocator, "{s}.{s}", .{ mpath, name });
    }
    return std.fmt.allocPrint(allocator, "{s}.{s}.{s}", .{ mpath, container_path, name });
}

/// The basename of a tar member without `.zig`: `std/heap/PageAllocator.zig`
/// becomes `PageAllocator`.
fn fileStem(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse path.len;
    var stem = path[slash + 1 ..];
    if (std.mem.endsWith(u8, stem, ".zig")) stem = stem[0 .. stem.len - ".zig".len];
    return stem;
}

/// The import path of a whole-file re-export signature
/// (`... = @import("path")`, with or without the trailing semicolon — the
/// scanner's span for a var declaration stops before it), or `null` for
/// anything else. The closing quote must be the last character, so member
/// re-exports (`= @import("f.zig").Member`) never match.
fn wholeFileImport(signature: []const u8) ?[]const u8 {
    var trimmed = std.mem.trim(u8, signature, " \t\r\n");
    if (std.mem.endsWith(u8, trimmed, ";")) {
        trimmed = std.mem.trimEnd(u8, trimmed[0 .. trimmed.len - 1], " \t");
    }
    if (!std.mem.endsWith(u8, trimmed, ")")) return null;
    const marker = "= @import(\"";
    const pos = std.mem.indexOf(u8, trimmed, marker) orelse return null;
    const start = pos + marker.len;
    if (trimmed.len <= start + 2 or trimmed[trimmed.len - 2] != '"') return null;
    const path = trimmed[start .. trimmed.len - 2];
    if (std.mem.indexOfScalar(u8, path, '"') != null) return null;
    return path;
}

/// The module path of the file a declaration's whole-file `@import` names,
/// when the declaration's canonical id is exactly that module path (the
/// declaration *is* the module). `null` otherwise.
fn absorbedTargetOf(
    allocator: std.mem.Allocator,
    file_path_index: *const std.StringHashMap(usize),
    module_paths: *const std.ArrayList(?[]const u8),
    file: corpus.TarFile,
    mpath: []const u8,
    decl: zigscan_ast.Decl,
) ?[]const u8 {
    const import_path = wholeFileImport(decl.signature_text) orelse return null;
    const dir = std.fs.path.dirname(file.path) orelse return null;
    const tar_path = std.fs.path.join(allocator, &.{ dir, import_path }) catch return null;
    defer allocator.free(tar_path);
    const target_fi = file_path_index.get(tar_path) orelse return null;
    const target_mpath = module_paths.items[target_fi] orelse return null;
    const full_id = joinId(allocator, mpath, decl.container_path, decl.name) catch return null;
    defer allocator.free(full_id);
    if (!std.mem.eql(u8, full_id, target_mpath)) return null;
    return target_mpath;
}

fn addDecl(ctx: *StdlibCtx, fp: *FilePass, decl: zigscan_ast.Decl, parent_idx: ?u32) !void {
    const g = ctx.g;
    const container_path = decl.container_path;
    const full_id = try joinId(ctx.allocator, fp.mpath, container_path, decl.name);
    defer ctx.allocator.free(full_id);

    // Whole-file re-exports are their module: no symbol node, docs and doc
    // examples belong to the module.
    if (absorbedTargetOf(ctx.allocator, ctx.file_path_index, ctx.module_paths, fp.file, fp.mpath, decl) != null) {
        if (container_path.len == 0) {
            try fp.root_nodes.append(ctx.allocator, .{ .name = decl.name, .node_idx = fp.module_node_idx });
        }
        try addDocExamples(ctx, fp, decl, fp.module_node_idx, fp.mpath);
        return;
    }

    // std.zig member re-exports: the declaration denotes another node, so
    // it gets no symbol node; its alias attaches to the target and its name
    // still resolves in signatures through `alias_targets`.
    var skip_node = false;
    var alias_target: ?[]const u8 = null;
    if (fp.is_std_root and container_path.len == 0 and decl.public) {
        const alias = try std.fmt.allocPrint(ctx.allocator, "std.{s}", .{decl.name});
        defer ctx.allocator.free(alias);
        if (ctx.exports.resolve(alias)) |entry| {
            if (!std.mem.eql(u8, entry.source_path, full_id)) {
                skip_node = true;
                alias_target = entry.source_path;
                const key = try ctx.allocator.dupe(u8, decl.name);
                fp.rec.alias_targets.put(key, entry.source_path) catch |err| {
                    ctx.allocator.free(key);
                    return err;
                };
            }
        }
    }

    if (skip_node) {
        if (container_path.len == 0) {
            try fp.root_nodes.append(ctx.allocator, .{ .name = decl.name, .node_idx = null });
        }
        try addPendingDocExamples(ctx, fp, decl, alias_target.?);
        return;
    }

    const aliases = try aliasesFor(ctx, full_id);
    defer ctx.allocator.free(aliases);
    const node_idx: ?u32 = g.addNode(.{
        .id = full_id,
        .kind = .symbol,
        .title = decl.name,
        .qualified_name = full_id,
        .summary = firstLine(decl.docs),
        .body = if (decl.docs.len != 0) decl.docs else null,
        .signature_text = decl.signature_text,
        .source_path = fp.file.path,
        .source_line = @intCast(decl.line),
        .aliases = aliases,
    }) catch |err| switch (err) {
        // Two declarations claiming one id (duplicate test names, for
        // example): the first node wins, the skip is diagnosed, and the
        // declaration keeps no edges. Zig forbids this for containers, so
        // no children can be stranded.
        error.DuplicateNode => blk: {
            const message = try std.fmt.allocPrint(
                ctx.allocator,
                "duplicate declaration id '{s}' skipped",
                .{full_id},
            );
            defer ctx.allocator.free(message);
            try appendOwnedDiag(ctx.allocator, ctx.diags, message, fp.file.path, decl.line);
            break :blk null;
        },
        else => return err,
    };

    if (container_path.len == 0) {
        try fp.root_nodes.append(ctx.allocator, .{ .name = decl.name, .node_idx = node_idx });
    }
    if (node_idx) |idx| {
        if (container_path.len == 0) {
            try g.addEdge(fp.module_node_idx, idx, .contains, 1.0, "module-membership");
        } else if (parent_idx) |p| {
            const parent_id = try std.fmt.allocPrint(ctx.allocator, "{s}.{s}", .{ fp.mpath, container_path });
            defer ctx.allocator.free(parent_id);
            try g.addEdge(idx, p, .member_of, 1.0, parent_id);
        }
        try addDocExamples(ctx, fp, decl, idx, full_id);
    }

    for (decl.children) |child| {
        try addDecl(ctx, fp, child, node_idx);
    }
}

/// The export aliases of `node_id` that can be attached: every alias the
/// export map records for the path, minus the node's own id and any alias
/// that would collide with an existing graph id (dropped and diagnosed).
/// The returned slice is always owned by `ctx.allocator`, even when empty.
fn aliasesFor(ctx: *StdlibCtx, node_id: []const u8) ![][]const u8 {
    const list = ctx.alias_map.get(node_id);
    const capacity = if (list) |l| l.items.len else 0;
    const out = try ctx.allocator.alloc([]const u8, capacity);
    var filled: usize = 0;
    if (list) |l| {
        for (l.items) |alias| {
            if (std.mem.eql(u8, alias, node_id)) continue;
            if (ctx.g.id_index.contains(alias) or ctx.g.alias_index.contains(alias)) {
                const message = try std.fmt.allocPrint(
                    ctx.allocator,
                    "export alias '{s}' dropped: it collides with an existing graph id",
                    .{alias},
                );
                defer ctx.allocator.free(message);
                try appendOwnedDiag(ctx.allocator, ctx.diags, message, null, null);
                continue;
            }
            out[filled] = alias;
            filled += 1;
        }
    }
    if (filled == capacity) return out;
    const kept = try ctx.allocator.alloc([]const u8, filled);
    @memcpy(kept, out[0..filled]);
    ctx.allocator.free(out);
    return kept;
}

/// The first line of a declaration's docs, for `summary`; `null` when empty.
fn firstLine(docs: []const u8) ?[]const u8 {
    if (docs.len == 0) return null;
    const end = std.mem.indexOfScalar(u8, docs, '\n') orelse docs.len;
    const line = std.mem.trim(u8, docs[0..end], " \t");
    if (line.len == 0) return null;
    return line;
}

// ---------------------------------------------------------------------------
// Doc-comment examples: fenced ``` blocks and indented doctest blocks.
// ---------------------------------------------------------------------------

const DocLine = struct { text: []const u8, line: usize };

const CodeBlock = struct {
    code: []const u8,
    line: usize,
};

fn freeCodeBlocks(allocator: std.mem.Allocator, blocks: []const CodeBlock) void {
    for (blocks) |b| allocator.free(b.code);
    allocator.free(blocks);
}

/// The contiguous `///` doc-comment lines directly above `decl_line`, in
/// source order, with 1-based line numbers.
fn docLinesAbove(
    allocator: std.mem.Allocator,
    scan: *const zigscan_ast.ScanResult,
    line_starts: []const usize,
    decl_line: usize,
) ![]DocLine {
    var lines = std.ArrayList(DocLine).empty;
    errdefer lines.deinit(allocator);
    if (decl_line < 2) return lines.toOwnedSlice(allocator);
    var idx: isize = @as(isize, @intCast(decl_line)) - 2;
    while (idx >= 0) {
        const line = lineSpan(scan.source, line_starts, @intCast(idx));
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (!std.mem.startsWith(u8, trimmed, "///")) break;
        try lines.append(allocator, .{ .text = line, .line = @intCast(idx + 1) });
        idx -= 1;
    }
    std.mem.reverse(DocLine, lines.items);
    return lines.toOwnedSlice(allocator);
}

fn lineSpan(source: []const u8, starts: []const usize, idx: usize) []const u8 {
    const start = starts[idx];
    const end = if (idx + 1 < starts.len) starts[idx + 1] - 1 else source.len;
    return source[start..end];
}

/// Splits doc-comment lines into code blocks: fenced ``` regions verbatim,
/// and indented runs that begin after a blank line (the doctest convention;
/// a run not preceded by a blank line is prose continuation). Indented runs
/// are dedented by their common indent.
fn extractCodeBlocks(allocator: std.mem.Allocator, doc_lines: []const DocLine) ![]CodeBlock {
    var blocks = std.ArrayList(CodeBlock).empty;
    errdefer freeCodeBlocks(allocator, blocks.items);

    var in_fence = false;
    var fence_buf = std.ArrayList(u8).empty;
    defer fence_buf.deinit(allocator);
    var fence_start: usize = 0;

    var run_buf = std.ArrayList(u8).empty;
    defer run_buf.deinit(allocator);
    var run_start: usize = 0;
    var in_run = false;
    var prev_blank = true;

    for (doc_lines) |doc_line| {
        const marker = std.mem.indexOf(u8, doc_line.text, "///").?;
        const content = doc_line.text[marker + 3 ..];
        const trimmed_content = std.mem.trim(u8, content, " \t");

        if (std.mem.startsWith(u8, std.mem.trimStart(u8, content, " "), "```")) {
            // A fence line never belongs to a code run.
            if (in_run) {
                try flushIndentedBlock(allocator, &blocks, &run_buf, run_start);
                in_run = false;
            }
            if (in_fence) {
                try appendCodeBlock(allocator, &blocks, fence_buf.items, fence_start);
                fence_buf.clearRetainingCapacity();
                in_fence = false;
            } else {
                in_fence = true;
                fence_start = doc_line.line + 1;
            }
            prev_blank = false;
            continue;
        }

        if (in_fence) {
            // Fenced content keeps its relative indent; one separator space
            // after the marker is not part of the code.
            try fence_buf.appendSlice(allocator, if (std.mem.startsWith(u8, content, " ")) content[1..] else content);
            try fence_buf.append(allocator, '\n');
            prev_blank = trimmed_content.len == 0;
            continue;
        }

        const indent = leadingSpaces(content);
        const is_candidate = indent >= 4 or (content.len > 0 and content[0] == '\t');
        if (is_candidate) {
            if (!in_run) {
                // Only a run that starts after a blank line (or the start
                // of the doc) is code; otherwise it is prose continuation.
                if (!prev_blank) {
                    prev_blank = trimmed_content.len == 0;
                    continue;
                }
                in_run = true;
                run_start = doc_line.line;
            }
            try run_buf.appendSlice(allocator, content);
            try run_buf.append(allocator, '\n');
        } else {
            if (in_run) {
                try flushIndentedBlock(allocator, &blocks, &run_buf, run_start);
                in_run = false;
            }
        }
        prev_blank = trimmed_content.len == 0;
    }
    if (in_fence) {
        // An unclosed fence runs to the end of the doc comment.
        try appendCodeBlock(allocator, &blocks, fence_buf.items, fence_start);
    }
    if (in_run) {
        try flushIndentedBlock(allocator, &blocks, &run_buf, run_start);
    }
    return blocks.toOwnedSlice(allocator);
}

fn leadingSpaces(content: []const u8) usize {
    var n: usize = 0;
    while (n < content.len and content[n] == ' ') n += 1;
    return n;
}

fn flushIndentedBlock(
    allocator: std.mem.Allocator,
    blocks: *std.ArrayList(CodeBlock),
    run_buf: *std.ArrayList(u8),
    run_start: usize,
) !void {
    // Dedent by the common indent of the run.
    var min_indent: ?usize = null;
    var iter = std.mem.splitScalar(u8, run_buf.items, '\n');
    while (iter.next()) |line| {
        if (line.len == 0) continue;
        const indent = leadingSpaces(line);
        if (min_indent == null or indent < min_indent.?) min_indent = indent;
    }
    const dedent = min_indent orelse 0;
    var dedented = std.ArrayList(u8).empty;
    defer dedented.deinit(allocator);
    iter = std.mem.splitScalar(u8, run_buf.items, '\n');
    var first = true;
    while (iter.next()) |line| {
        if (!first) try dedented.append(allocator, '\n');
        first = false;
        if (line.len >= dedent) {
            try dedented.appendSlice(allocator, line[dedent..]);
        } else {
            try dedented.appendSlice(allocator, std.mem.trimStart(u8, line, " "));
        }
    }
    try appendCodeBlock(allocator, blocks, dedented.items, run_start);
    run_buf.clearRetainingCapacity();
}

fn appendCodeBlock(
    allocator: std.mem.Allocator,
    blocks: *std.ArrayList(CodeBlock),
    joined: []const u8,
    line: usize,
) !void {
    // Trim leading and trailing blank lines.
    var start: usize = 0;
    var end = joined.len;
    while (start < end and joined[start] == '\n') start += 1;
    while (end > start and joined[end - 1] == '\n') end -= 1;
    const code = try allocator.dupe(u8, joined[start..end]);
    errdefer allocator.free(code);
    try blocks.append(allocator, .{ .code = code, .line = line });
}

/// Mints owned example nodes for the code blocks in a declaration's docs.
fn addDocExamples(ctx: *StdlibCtx, fp: *FilePass, decl: zigscan_ast.Decl, owner_idx: u32, owner_id: []const u8) !void {
    const doc_lines = try docLinesAbove(ctx.allocator, fp.scan, fp.line_starts, decl.line);
    defer ctx.allocator.free(doc_lines);
    const blocks = try extractCodeBlocks(ctx.allocator, doc_lines);
    defer freeCodeBlocks(ctx.allocator, blocks);
    for (blocks) |block| {
        if (block.code.len == 0) continue;
        const gop = try ctx.owner_ordinals.getOrPut(owner_idx);
        if (!gop.found_existing) gop.value_ptr.* = 0;
        const ordinal = gop.value_ptr.*;
        gop.value_ptr.* += 1;
        const ex_id = try std.fmt.allocPrint(
            ctx.allocator,
            "example:{s}:{d}",
            .{ owner_id, ordinal },
        );
        defer ctx.allocator.free(ex_id);
        const ex_idx = try ctx.g.addNode(.{
            .id = ex_id,
            .kind = .example,
            .title = blockTitle(block.code),
            .body = block.code,
            .source_path = fp.file.path,
            .source_line = @intCast(block.line),
        });
        try ctx.g.addEdge(ex_idx, owner_idx, .example_of, 1.0, "");
        try ctx.g.addEdge(owner_idx, ex_idx, .documents, 1.0, "");
    }
}

/// Like `addDocExamples`, but for a declaration whose node does not exist
/// (a skipped std.zig member re-export): the example code is captured as
/// owned, and the node plus edges are minted after every node exists under
/// the target's one ordinal sequence.
fn addPendingDocExamples(ctx: *StdlibCtx, fp: *FilePass, decl: zigscan_ast.Decl, target_path: []const u8) !void {
    const doc_lines = try docLinesAbove(ctx.allocator, fp.scan, fp.line_starts, decl.line);
    defer ctx.allocator.free(doc_lines);
    const blocks = try extractCodeBlocks(ctx.allocator, doc_lines);
    defer freeCodeBlocks(ctx.allocator, blocks);
    for (blocks) |block| {
        if (block.code.len == 0) continue;
        const code = try ctx.allocator.dupe(u8, block.code);
        ctx.pending_examples.append(ctx.allocator, .{
            .target_path = target_path,
            .source_file = fp.file.path,
            .code = code,
            .line = block.line,
        }) catch |err| {
            ctx.allocator.free(code);
            return err;
        };
    }
}

fn blockTitle(code: []const u8) []const u8 {
    var iter = std.mem.splitScalar(u8, code, '\n');
    while (iter.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t");
        if (trimmed.len != 0) return trimmed;
    }
    return "example";
}

// ---------------------------------------------------------------------------
// Reference pass: approximate edges for resolvable targets only.
// ---------------------------------------------------------------------------

const keywords = [_][]const u8{
    "addfunction", "align",    "allowzero",   "and",         "anyframe",
    "asm",         "async",    "callconv",    "catch",       "comptime",
    "const",       "continue", "defer",       "else",        "enum",
    "errdefer",    "extern",   "export",      "fn",          "for",
    "if",          "inline",   "linksection", "main_pid",    "noalias",
    "nosuspend",   "null",     "opaque",      "or",          "orelse",
    "packed",      "pub",      "readonly",    "resend",      "resume",
    "return",      "struct",   "switch",      "suspend",     "test",
    "threadlocal", "true",     "false",       "unreachable", "undefined",
    "var",         "while",    "error",
};

fn isKeyword(word: []const u8) bool {
    for (keywords) |keyword| {
        if (std.mem.eql(u8, keyword, word)) return true;
    }
    return false;
}

fn referencePass(
    ctx: *StdlibCtx,
    files: []const corpus.TarFile,
    records: []const FileRecord,
    unresolved: *std.StringHashMap(void),
) !void {
    for (records, 0..) |*rec, fi| {
        const is_std_root = std.mem.eql(u8, files[fi].path, zigscan_modules.std_root_path);
        for (rec.start..rec.end) |ni| {
            const node_idx: u32 = @intCast(ni);
            const node = ctx.g.nodes.items[node_idx];
            if (node.signature_text) |sig| {
                try scanSignatureRefs(ctx, rec, node_idx, node, sig, is_std_root, unresolved);
            }
            if (node.body) |body| {
                try scanDocRefs(ctx, rec, node_idx, node, body, is_std_root, unresolved);
            }
        }
    }
}

const TailInfo = struct {
    fn_like: bool,
    tail_start: ?usize,
};

/// Function-likeness and the start of the return-type tail: the region
/// after the last depth-zero `)` of a signature.
fn sigTailInfo(sig: []const u8) TailInfo {
    var depth: i32 = 0;
    var last_close: ?usize = null;
    var fn_like = false;
    var i: usize = 0;
    while (i < sig.len) {
        const c = sig[i];
        if (c == '"') {
            i = skipQuoted(sig, i);
            continue;
        }
        if (c == '/' and i + 1 < sig.len and sig[i + 1] == '/') {
            while (i < sig.len and sig[i] != '\n') i += 1;
            continue;
        }
        if (isIdentifierStart(c)) {
            const start = i;
            i += 1;
            while (i < sig.len and isIdentifierByte(sig[i])) i += 1;
            if (std.mem.eql(u8, sig[start..i], "fn")) fn_like = true;
            continue;
        }
        if (c == '(') {
            depth += 1;
        } else if (c == ')') {
            depth -= 1;
            if (depth == 0) last_close = i;
            if (depth < 0) depth = 0;
        }
        i += 1;
    }
    return .{
        .fn_like = fn_like,
        .tail_start = if (last_close) |lc| lc + 1 else null,
    };
}

fn scanSignatureRefs(
    ctx: *StdlibCtx,
    rec: *const FileRecord,
    node_idx: u32,
    node: graph.Node,
    sig: []const u8,
    is_std_root: bool,
    unresolved: *std.StringHashMap(void),
) !void {
    const tail = sigTailInfo(sig);
    var i: usize = 0;
    while (i < sig.len) {
        const c = sig[i];
        if (c == '"' or c == '\'') {
            i = skipQuoted(sig, i);
            continue;
        }
        if (c == '/' and i + 1 < sig.len and sig[i + 1] == '/') {
            while (i < sig.len and sig[i] != '\n') i += 1;
            continue;
        }
        if (c == '/' and i + 1 < sig.len and sig[i + 1] == '*') {
            i += 2;
            while (i + 1 < sig.len and !(sig[i] == '*' and sig[i + 1] == '/')) i += 1;
            i = @min(sig.len, i + 2);
            continue;
        }

        const start = i;
        var token: []const u8 = undefined;
        if (c == '@' and i + 1 < sig.len and isIdentifierStart(sig[i + 1])) {
            i += 1;
            while (i < sig.len and isIdentifierByte(sig[i])) i += 1;
            token = sig[start..i];
        } else if (isIdentifierStart(c)) {
            i += 1;
            while (i < sig.len and isIdentifierByte(sig[i])) i += 1;
            // Dotted chains are one token: `std.mem.Allocator`, `Self.init`.
            while (i + 1 < sig.len and sig[i] == '.' and isIdentifierStart(sig[i + 1])) {
                i += 2;
                while (i < sig.len and isIdentifierByte(sig[i])) i += 1;
            }
            token = sig[start..i];
        } else {
            i += 1;
            continue;
        }

        const end = i;
        if (isKeyword(token)) continue;
        if (std.mem.eql(u8, token, node.title)) continue;

        const next = nextNonSpace(sig, end);
        const prev = prevNonSpace(sig, start);

        // An identifier followed by `:` names a parameter or a declared
        // field (`self: *Self`, `count: usize`); it is not a reference, not
        // even when it equals a top-level name.
        if (next == ':') continue;

        const kind: graph.EdgeKind = if (next == '(')
            .calls
        else if (tail.fn_like and tail.tail_start != null and start >= tail.tail_start.?)
            .returns
        else if (prev != 0 and isTypePunct(sig[prev]))
            .uses_type
        else
            .references;

        const target = try resolveRef(ctx, rec, token, is_std_root);
        if (target) |dst| {
            ctx.g.addEdge(node_idx, dst, kind, 1.0, token) catch |err| switch (err) {
                // The same target in the same role appears more than once;
                // the first occurrence is the edge.
                error.DuplicateEdge => continue,
                else => return err,
            };
        } else {
            try unresolved.put(token, {});
        }
    }
}

/// Backticked identifiers in doc prose: `` `name` `` spans that are exactly
/// a dotted identifier become `references` candidates.
fn scanDocRefs(
    ctx: *StdlibCtx,
    rec: *const FileRecord,
    node_idx: u32,
    node: graph.Node,
    body: []const u8,
    is_std_root: bool,
    unresolved: *std.StringHashMap(void),
) !void {
    var i: usize = 0;
    while (i < body.len) {
        if (body[i] != '`') {
            i += 1;
            continue;
        }
        const start = i + 1;
        var end = start;
        while (end < body.len and (isIdentifierByte(body[end]) or body[end] == '.')) end += 1;
        if (end >= body.len or body[end] != '`' or end == start) {
            i += 1;
            continue;
        }
        i = end + 1;
        const token = body[start..end];
        if (!validDotted(token)) continue;
        if (isKeyword(token)) continue;
        if (std.mem.eql(u8, token, node.title)) continue;
        const target = try resolveRef(ctx, rec, token, is_std_root);
        if (target) |dst| {
            ctx.g.addEdge(node_idx, dst, .references, 1.0, token) catch |err| switch (err) {
                error.DuplicateEdge => continue,
                else => return err,
            };
        } else {
            try unresolved.put(token, {});
        }
    }
}

fn validDotted(token: []const u8) bool {
    if (token.len == 0 or token[0] == '.' or token[token.len - 1] == '.') return false;
    var i: usize = 0;
    while (i < token.len) : (i += 1) {
        const c = token[i];
        if (c == '.') {
            // A dot must sit between two identifier bytes: no leading,
            // trailing, doubled, or glued-to-punctuation dots.
            if (i == 0 or i + 1 >= token.len or token[i + 1] == '.') return false;
            if (!isIdentifierStart(token[i - 1])) return false;
        } else if (!isIdentifierByte(c)) {
            return false;
        }
    }
    return true;
}

/// Resolves one reference token to a graph node: `@` builtins, `std.*`
/// export aliases, primitives, unique same-file top-level names, and (in
/// std.zig) skipped alias declarations. `null` means unresolved; an
/// allocation failure propagates instead of masquerading as one.
fn resolveRef(
    ctx: *StdlibCtx,
    rec: *const FileRecord,
    token: []const u8,
    is_std_root: bool,
) !?u32 {
    const g = ctx.g;
    if (token[0] == '@') {
        const id = try std.fmt.allocPrint(g.allocator, "{s}{s}", .{ builtins.idPrefix(), token });
        defer g.allocator.free(id);
        return g.byId(id);
    }
    if (std.mem.startsWith(u8, token, "std.")) {
        const entry = ctx.exports.resolve(token) orelse return null;
        return g.byId(entry.source_path);
    }
    if (builtins.isPrimitive(token)) {
        const id = try std.fmt.allocPrint(g.allocator, "{s}{s}", .{ builtins.idPrefix(), token });
        defer g.allocator.free(id);
        return g.byId(id);
    }
    if (rec.names.get(token)) |idx| return idx;
    if (is_std_root) {
        if (rec.alias_targets.get(token)) |target_path| {
            return g.byId(target_path);
        }
    }
    return null;
}

fn nextNonSpace(text: []const u8, from: usize) u8 {
    var i = from;
    while (i < text.len and (text[i] == ' ' or text[i] == '\t' or text[i] == '\n' or text[i] == '\r')) i += 1;
    return if (i < text.len) text[i] else 0;
}

fn prevNonSpace(text: []const u8, before: usize) usize {
    if (before == 0) return 0;
    var i = before - 1;
    while (i > 0 and (text[i] == ' ' or text[i] == '\t' or text[i] == '\n' or text[i] == '\r')) i -= 1;
    return if (text[i] == ' ' or text[i] == '\t' or text[i] == '\n' or text[i] == '\r') 0 else i;
}

fn isTypePunct(c: u8) bool {
    return c == ':' or c == '*' or c == '?' or c == '[' or c == ']' or c == '!';
}
const testing = std.testing;

fn countExampleOwners(g: *const graph.Graph, owner_kind: graph.NodeKind) usize {
    var n: usize = 0;
    for (g.edges.items) |edge| {
        if (edge.kind != .example_of) continue;
        if (g.nodes.items[edge.dst].kind == owner_kind) n += 1;
    }
    return n;
}

test "pinned corpus assembles without dangling edges" {
    var c = try corpus.load("vendor/zig-0.17.1", testing.allocator);
    defer c.deinit();
    var a = try assemble(testing.allocator, &c);
    defer a.deinit();

    try a.graph.validate();
    try testing.expect(a.stats.examples > 0);
    try testing.expectEqual(@as(usize, 0), a.graph.danglingEdgeCount());

    // Manifest counts match the assembled graph.
    try testing.expectEqual(@as(usize, c.manifest.counts.headings), countKind(&a.graph, .section));
    try testing.expectEqual(@as(usize, c.manifest.counts.grammar_rules), countKind(&a.graph, .grammar));
    try testing.expectEqual(@as(usize, c.manifest.counts.std_files), countKind(&a.graph, .module));
    try testing.expectEqual(@as(usize, c.manifest.counts.ast_candidates), a.stats.declarations);

    // Every example has exactly one owner and no invariant is violated.
    try testing.expectEqual(@as(usize, 0), a.graph.issues.items.len);
    try testing.expectEqual(@as(usize, c.manifest.counts.pre_blocks), countExampleOwners(&a.graph, .section));

    // `///` doc-comment examples are owned by stdlib symbols or modules.
    const doc_owned = countExampleOwners(&a.graph, .symbol) + countExampleOwners(&a.graph, .module);
    try testing.expect(doc_owned > 0);
    try testing.expect(a.stats.examples >= c.manifest.counts.pre_blocks + doc_owned);

    // No std file failed to parse.
    for (a.diagnostics) |d| {
        try testing.expect(std.mem.indexOf(u8, d.message, "parse error") == null);
    }

    // Builtins: primitive types and `@` builtins from the reference.
    try testing.expect(a.graph.byId("builtin:u8") != null);
    try testing.expect(a.graph.byId("builtin:comptime_float") != null);
    try testing.expect(a.graph.byId("builtin:@TypeOf") != null);
    try testing.expect(a.graph.byId("builtin:@intCast") != null);

    // An export alias indexes the same node as the canonical source path.
    const canonical = a.graph.byId("std.array_list.Aligned");
    try testing.expect(canonical != null);
    try testing.expectEqual(canonical, a.graph.byId("std.ArrayListAligned"));

    // Guidance and the curated concept table are present.
    try testing.expect(countKind(&a.graph, .guidance) > 0);
    try testing.expect(a.graph.byId("concept:interface") != null);
    try testing.expect(a.graph.byId("concept:RAII") != null);

    // Counters are reported, not silent.
    try testing.expect(a.stats.exclusions > 0);
    try testing.expect(a.stats.unresolved > 0);
}

test "assembly is deterministic across builds" {
    var c = try corpus.load("vendor/zig-0.17.1", testing.allocator);
    defer c.deinit();
    var a1 = try assemble(testing.allocator, &c);
    defer a1.deinit();
    var a2 = try assemble(testing.allocator, &c);
    defer a2.deinit();

    try testing.expectEqualDeep(a1.stats, a2.stats);
    try testing.expectEqual(a1.graph.nodes.items.len, a2.graph.nodes.items.len);
    for (a1.graph.nodes.items, a2.graph.nodes.items) |n1, n2| {
        try testing.expectEqualStrings(n1.id, n2.id);
    }
    const e1 = try a1.graph.sortedEdges();
    defer testing.allocator.free(e1);
    const e2 = try a2.graph.sortedEdges();
    defer testing.allocator.free(e2);
    try testing.expectEqual(e1.len, e2.len);
    for (e1, e2) |x, y| {
        try testing.expectEqual(x.src, y.src);
        try testing.expectEqual(x.dst, y.dst);
        try testing.expectEqual(x.kind, y.kind);
        try testing.expectEqualStrings(x.evidence, y.evidence);
    }
}

test "assemble rejects a corpus that fails verification" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;

    // The manifest pins a langref hash the fixture content does not have.
    const manifest =
        \\{"version": "0.17.1",
        \\ "files": [
        \\  {"path": "langref.html", "url": "https://example.invalid/langref", "bytes": 1, "sha256": "0000000000000000000000000000000000000000000000000000000000000000"},
        \\  {"path": "sources.tar", "url": "https://example.invalid/std", "bytes": 1, "sha256": "0000000000000000000000000000000000000000000000000000000000000000"}
        \\ ],
        \\ "counts": {"headings": 0, "pre_blocks": 0, "grammar_rules": 0, "std_files": 0, "std_bytes": 0}
        \\}
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "manifest.json", .data = manifest });
    try tmp.dir.writeFile(io, .{ .sub_path = "langref.html", .data = "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sources.tar", .data = "y" });

    const path = try fixturePath(tmp);
    defer testing.allocator.free(path);
    var c = try corpus.load(path, testing.allocator);
    defer c.deinit();
    try testing.expectError(error.HashMismatch, assemble(testing.allocator, &c));
}

/// Path of a `tmpDir` fixture as a plain path relative to the process cwd.
fn fixturePath(tmp: testing.TmpDir) ![]u8 {
    return std.fs.path.join(testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
}

// ---------------------------------------------------------------------------
// Mini-corpus integration fixture: a hand-built corpus that pins the
// fine-grained assembly semantics (re-export absorption, alias attachment,
// doc examples, guidance, concepts) without the two-minute pinned corpus.
// ---------------------------------------------------------------------------

const mini_std_zig =
    \\/// The root module.
    \\pub const foo = @import("foo.zig");
    \\pub const helper = @import("foo.zig").helper;
    \\pub const Bar = foo.Bar;
    \\
;

const mini_foo_zig =
    \\/// Foo docs.
    \\///
    \\/// ```zig
    \\/// const y = foo.helper();
    \\/// ```
    \\pub const Bar = struct {
    \\    /// Returns the size.
    \\    pub fn size(self: *Bar) usize {
    \\        return 1;
    \\    }
    \\};
    \\
    \\pub fn helper() usize {
    \\    return 1;
    \\}
    \\
    \\pub fn useHelper(Bar: usize) usize {
    \\    return Bar;
    \\}
    \\
;

const mini_concept_headings = [_][]const u8{
    "Tagged-union",            "union",
    "Errors",                  "try",
    "catch",                   "errdefer",
    "Error-Set-Type",          "Optionals",
    "null",                    "Compile-Time-Parameters",
    "Generic-Data-Structures", "comptime",
    "inline-for",              "Compile-Time-Expressions",
    "defer",
};

fn miniLangref(allocator: std.mem.Allocator) ![]const u8 {
    var buf = std.ArrayList(u8).empty;
    errdefer buf.deinit(allocator);
    try buf.appendSlice(allocator,
        \\<!doctype html>
        \\<html><body>
        \\<h2 id="A">Alpha</h2>
        \\<p>Prefer explicit names. This body has no marker.</p>
        \\<figure><figcaption class="peg-cap">grammar.peg</figcaption><pre>Root &lt;- Expr
        \\Expr &lt;- 'x'</pre></figure>
        \\<pre>const x = 1;</pre>
    );
    for (mini_concept_headings) |id| {
        const heading = try std.fmt.allocPrint(allocator, "<h2 id=\"{s}\">{s}</h2>", .{ id, id });
        defer allocator.free(heading);
        try buf.appendSlice(allocator, heading);
    }
    try buf.appendSlice(allocator, "</body></html>");
    return buf.toOwnedSlice(allocator);
}

fn sha256Hex(data: []const u8) [std.crypto.hash.sha2.Sha256.digest_length * 2]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// Writes manifest, langref, and a tar of the mini std sources into a
/// `tmpDir`; the manifest hashes are computed from the same bytes, so the
/// corpus verifies.
fn writeMiniCorpus(tmp: testing.TmpDir) !void {
    try writeMiniCorpusWith(tmp, mini_std_zig);
}

fn writeMiniCorpusWith(tmp: testing.TmpDir, std_zig: []const u8) !void {
    const io = testing.io;
    const langref_html = try miniLangref(testing.allocator);
    defer testing.allocator.free(langref_html);

    var aw = std.Io.Writer.Allocating.init(testing.allocator);
    defer aw.deinit();
    var tar_writer = std.tar.Writer{ .underlying_writer = &aw.writer };
    try tar_writer.writeFileBytes("std/std.zig", std_zig, .{});
    try tar_writer.writeFileBytes("std/foo.zig", mini_foo_zig, .{});
    const tar_bytes = try aw.toOwnedSlice();
    defer testing.allocator.free(tar_bytes);

    const langref_hash = sha256Hex(langref_html);
    const tar_hash = sha256Hex(tar_bytes);
    var manifest_buffer: [1024]u8 = undefined;
    const manifest = try std.fmt.bufPrint(
        &manifest_buffer,
        \\{{
        \\  "version": "0.17.1",
        \\  "files": [
        \\    {{"path": "langref.html", "url": "https://example.invalid/langref", "bytes": {d}, "sha256": "{s}"}},
        \\    {{"path": "sources.tar", "url": "https://example.invalid/std", "bytes": {d}, "sha256": "{s}"}}
        \\  ],
        \\  "counts": {{"headings": 0, "pre_blocks": 0, "grammar_rules": 0, "std_files": 0, "std_bytes": 0}}
        \\}}
    ,
        .{ langref_html.len, &langref_hash, tar_bytes.len, &tar_hash },
    );

    try tmp.dir.writeFile(io, .{ .sub_path = "manifest.json", .data = manifest });
    try tmp.dir.writeFile(io, .{ .sub_path = "langref.html", .data = langref_html });
    try tmp.dir.writeFile(io, .{ .sub_path = "sources.tar", .data = tar_bytes });
}

fn findEdge(g: *const graph.Graph, src_id: []const u8, dst_id: []const u8, kind: graph.EdgeKind) ?graph.Edge {
    const src = g.byId(src_id) orelse return null;
    const dst = g.byId(dst_id) orelse return null;
    for (g.edges.items) |edge| {
        if (edge.src == src and edge.dst == dst and edge.kind == kind) return edge;
    }
    return null;
}

test "mini corpus: re-exports absorb, aliases attach, references stay scoped" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeMiniCorpus(tmp);

    const path = try fixturePath(tmp);
    defer testing.allocator.free(path);
    var c = try corpus.load(path, testing.allocator);
    defer c.deinit();
    var a = try assemble(testing.allocator, &c);
    defer a.deinit();

    try a.graph.validate();
    try testing.expectEqual(@as(usize, 0), a.graph.issues.items.len);

    // Two modules: `std` (std.zig) and `std.foo` (foo.zig). The whole-file
    // re-export `pub const foo = @import("foo.zig")` in std.zig is absorbed:
    // its docs become the module body, and it gets no symbol node.
    try testing.expectEqual(@as(usize, 2), countKind(&a.graph, .module));
    const foo_module = a.graph.byId("std.foo").?;
    try testing.expectEqualStrings("The root module.", a.graph.nodes.items[foo_module].body.?);
    try testing.expect(a.graph.byId("std.foo.foo") == null);

    // The member re-exports get no canonical symbol nodes; their aliases
    // index the canonical nodes.
    try testing.expect(!a.graph.id_index.contains("std.Bar"));
    try testing.expect(!a.graph.id_index.contains("std.helper"));
    const bar = a.graph.byId("std.foo.Bar").?;
    try testing.expectEqual(bar, a.graph.byId("std.Bar").?);
    const helper = a.graph.byId("std.foo.helper").?;
    try testing.expectEqual(helper, a.graph.byId("std.helper").?);
    try testing.expectEqualStrings("std.foo.helper", a.graph.nodes.items[helper].id);

    // Doc-comment examples are owned by their symbol.
    const doc_example = a.graph.byId("example:std.foo.Bar:0").?;
    try testing.expectEqualStrings("const y = foo.helper();", a.graph.nodes.items[doc_example].body.?);
    try testing.expect(findEdge(&a.graph, "example:std.foo.Bar:0", "std.foo.Bar", .example_of) != null);
    try testing.expect(findEdge(&a.graph, "std.foo.Bar", "example:std.foo.Bar:0", .documents) != null);

    // Reference edges: `size` uses its receiver type and returns a builtin;
    // a parameter name is not a reference, even when it equals a top-level
    // name (`useHelper(Bar: usize)`).
    try testing.expect(findEdge(&a.graph, "std.foo.Bar.size", "std.foo.Bar", .uses_type) != null);
    try testing.expect(findEdge(&a.graph, "std.foo.Bar.size", "builtin:usize", .returns) != null);
    try testing.expect(findEdge(&a.graph, "std.foo.useHelper", "builtin:usize", .returns) != null);
    try testing.expect(findEdge(&a.graph, "std.foo.useHelper", "std.foo.Bar", .references) == null);
    // `self:` is a parameter name, never a reference.
    try testing.expect(findEdge(&a.graph, "std.foo.Bar.size", "self", .references) == null);

    // The language reference contributes sections, examples, and grammar.
    try testing.expectEqual(@as(usize, 16), countKind(&a.graph, .section));
    try testing.expect(findEdge(&a.graph, "example:lang:A:0", "grammar:Root", .grammar_example) != null);
    try testing.expect(findEdge(&a.graph, "example:lang:A:0", "grammar:Expr", .grammar_example) != null);
    try testing.expect(findEdge(&a.graph, "grammar:Root", "grammar:Expr", .grammar_ref) != null);
    try testing.expect(findEdge(&a.graph, "example:lang:A:1", "lang:A", .example_of) != null);
    try testing.expectEqualStrings("example 1", a.graph.nodes.items[a.graph.byId("example:lang:A:1").?].title);

    // Guidance keeps the exact sentence and points at its section.
    const guidance = a.graph.byId("guidance:A:0").?;
    try testing.expectEqualStrings("Prefer explicit names.", a.graph.nodes.items[guidance].body.?);
    try testing.expect(findEdge(&a.graph, "guidance:A:0", "lang:A", .guidance_for) != null);

    // The committed concept table resolves against the mini corpus.
    try testing.expect(a.graph.byId("concept:interface") != null);
    try testing.expect(a.graph.byId("concept:RAII") != null);

    // Declarations counted: 3 in std.zig, 4 in foo.zig.
    try testing.expectEqual(@as(usize, 7), a.stats.declarations);
}

/// A std.zig variant whose `Bar` member re-export carries its own fenced
/// doc example, so the alias target (`std.foo.Bar`) receives both its own
/// declaration's example and a deferred one.
const mini_std_zig_deferred =
    \\/// The root module.
    \\pub const foo = @import("foo.zig");
    \\pub const helper = @import("foo.zig").helper;
    \\/// An alias for `Bar`.
    \\///
    \\/// ```zig
    \\/// const z: usize = 1;
    \\/// ```
    \\pub const Bar = foo.Bar;
    \\
;

test "mini corpus: deferred and own doc examples share one ordinal sequence" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeMiniCorpusWith(tmp, mini_std_zig_deferred);

    const path = try fixturePath(tmp);
    defer testing.allocator.free(path);
    var c = try corpus.load(path, testing.allocator);
    defer c.deinit();
    var a = try assemble(testing.allocator, &c);
    defer a.deinit();

    try a.graph.validate();
    // `std.foo.Bar` owns its own fenced example (ordinal 0) and the example
    // deferred from the std.zig alias declaration; both mint from the one
    // per-owner ordinal sequence, so the ids cannot collide.
    const own = a.graph.byId("example:std.foo.Bar:0").?;
    try testing.expectEqualStrings("const y = foo.helper();", a.graph.nodes.items[own].body.?);
    const deferred = a.graph.byId("example:std.foo.Bar:1").?;
    try testing.expectEqualStrings("const z: usize = 1;", a.graph.nodes.items[deferred].body.?);
    // Both are owned by the canonical Bar node, exactly once each.
    try testing.expect(findEdge(&a.graph, "example:std.foo.Bar:0", "std.foo.Bar", .example_of) != null);
    try testing.expect(findEdge(&a.graph, "example:std.foo.Bar:1", "std.foo.Bar", .example_of) != null);
    try testing.expectEqual(@as(usize, 0), a.graph.issues.items.len);
}
