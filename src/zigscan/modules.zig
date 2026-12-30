//! Export map, canonical aliases, and module paths for the std module.
//!
//! `std/std.zig` re-exports the standard library under short aliases
//! (`pub const ArrayList = array_list.Aligned;`, `pub const Io =
//! @import("Io.zig");`). This module records every top-level public
//! declaration of `std.zig` as an `Export` whose `source_file` and
//! `source_path` point at the canonical, source-relative declaration.
//! Alias chains are followed statically when they are resolvable inside
//! `std.zig`; this is not full Zig name resolution.

const std = @import("std");
const corpus = @import("corpus");
const scanner = @import("ast.zig");

/// One export of the std module: the alias path users write (`std.ArrayList`)
/// and the canonical declaration it denotes. `source_file` is the source
/// tar member (`std/array_list.zig`); `source_path` is the canonical
/// source-relative module path (`std.array_list.ArrayList`). For a whole-file
/// re-export (`pub const Io = @import("Io.zig")`), `source_path` is the
/// module path of the file itself (`std.Io`).
pub const Export = struct {
    alias: []const u8,
    source_file: []const u8,
    source_path: []const u8,
};

/// The export map of the std module. Owns `entries` and every string inside
/// them, plus every collision and unresolved message; released by `deinit`.
/// `scratch_alloc` (the allocator of the `scratch` arena) backs the extended
/// paths `resolve` returns: those strings stay valid until the map is
/// deinited.
pub const ExportMap = struct {
    allocator: std.mem.Allocator,
    entries: []Export,
    /// Aliases that collide: several export paths for one declaration, or
    /// one alias claimed by two declarations. Every collision is recorded;
    /// resolution stays deterministic (shortest alias, then lexicographic).
    collisions: []scanner.Diagnostic,
    /// Public `std.zig` declarations whose alias chain is not statically
    /// resolvable (missing import target, unknown base, cycle). They get no
    /// entry; this channel keeps the fact from being silent.
    unresolved: []scanner.Diagnostic,
    scratch: *std.heap.ArenaAllocator,
    /// Value copy of `scratch.allocator()`: allocating through it needs no
    /// mutable receiver, so `resolve` can stay `*const`. The arena is
    /// heap-allocated so this pointer outlives `build`'s stack frame.
    scratch_alloc: std.mem.Allocator,
    /// Structured OOM channel for `resolve`: its `?Export` return type cannot
    /// carry an error, so a scratch allocation failure is counted here rather
    /// than passing silently.
    scratch_ooms: std.atomic.Value(u64),

    pub fn deinit(self: *ExportMap) void {
        for (self.entries) |entry| {
            self.allocator.free(entry.alias);
            self.allocator.free(entry.source_file);
            self.allocator.free(entry.source_path);
        }
        self.allocator.free(self.entries);
        for (self.collisions) |collision| self.allocator.free(collision.message);
        self.allocator.free(self.collisions);
        for (self.unresolved) |diagnostic| self.allocator.free(diagnostic.message);
        self.allocator.free(self.unresolved);
        self.scratch.deinit();
        self.allocator.destroy(self.scratch);
        self.* = undefined;
    }

    /// Number of scratch allocations `resolve` has failed with OOM so far.
    /// The `?Export` return type cannot carry an error, so consumption
    /// requirement: graph callers that resolve alias paths should check this
    /// is zero after resolving; a nonzero count means some extensions
    /// returned null under memory pressure.
    pub fn scratchOomCount(self: *const ExportMap) u64 {
        return self.scratch_ooms.load(.monotonic);
    }

    /// Resolve an alias path. Exact matches win; otherwise the longest
    /// dot-boundary alias prefix is resolved and the remainder appended to
    /// its canonical path (`std.fs.File` extends the `std.fs` module export).
    /// This is alias resolution, not Zig name resolution: the remainder is
    /// never verified to exist in the target file.
    pub fn resolve(self: *const ExportMap, path: []const u8) ?Export {
        for (self.entries) |entry| {
            if (std.mem.eql(u8, entry.alias, path)) return entry;
        }
        var best: ?Export = null;
        for (self.entries) |entry| {
            if (path.len <= entry.alias.len) continue;
            if (path[entry.alias.len] != '.') continue;
            if (!std.mem.eql(u8, entry.alias, path[0..entry.alias.len])) continue;
            if (best == null or entry.alias.len > best.?.alias.len) best = entry;
        }
        const prefix = best orelse return null;
        const rest = path[prefix.alias.len + 1 ..];
        // The extended path lives in the map's scratch arena; it stays valid
        // until `deinit`, which is how a `?Export` return can hand back a
        // composed string without the caller owning an allocation. The
        // return type cannot carry an error, so an allocation failure is
        // recorded in the map's OOM channel instead of passing silently.
        const source_path = std.fmt.allocPrint(
            self.scratch_alloc,
            "{s}.{s}",
            .{ prefix.source_path, rest },
        ) catch {
            // The counter is mutable state behind a const receiver, which is
            // exactly what atomics are for.
            _ = @constCast(&self.scratch_ooms).fetchAdd(1, .monotonic);
            return null;
        };
        return .{
            .alias = path,
            .source_file = prefix.source_file,
            .source_path = source_path,
        };
    }
};

pub const Error = error{
    /// The file list does not contain `std/std.zig`.
    MissingStdRoot,
    /// `std/std.zig` does not parse; an export map over a broken root file
    /// would be invented structure.
    StdParseFailed,
    /// An allocation failed. The map is not built at all rather than built
    /// silently incomplete: OOM never masquerades as "not an alias".
    OutOfMemory,
};

/// A statically resolvable alias expression found in `std.zig`: either an
/// `@import("file")` target or a local identifier base, each optionally
/// extended with dotted member names (`@import("fs.zig").path`,
/// `array_list.Aligned`). Slices borrow the source buffer owned by `build`.
const Ref = struct {
    import_path: ?[]const u8 = null,
    base: ?[]const u8 = null,
    fields: []const []const u8 = &.{},
};

/// What an alias resolves to: the canonical source file and path, and
/// whether the target is a whole file (a module), so that dotted member
/// paths may extend it. Strings borrow from the build arena or the corpus.
const Target = struct {
    source_file: []const u8,
    source_path: []const u8,
    is_module: bool,
};

/// One top-level declaration of `std.zig`, public or not. `init` is the
/// statically resolvable alias expression, null for containers, if-expressions,
/// functions, and anything else that is not an alias.
const StdDecl = struct {
    name: []const u8,
    line: usize,
    column: usize,
    public: bool,
    init: ?Ref,
};

/// An export row plus the position in `std.zig` it was declared at, for
/// collision diagnostics. Rows are owned by `build`; the exported strings
/// are duplicated into the caller's allocator before the arena dies.
const EntryRow = struct {
    exp: Export,
    line: usize,
    column: usize,
};

const BuildCtx = struct {
    arena_alloc: std.mem.Allocator,
    files: []const corpus.TarFile,
    decls: std.ArrayList(StdDecl),
    /// Stack of alias names currently being resolved; catches cycles such as
    /// `pub const A = B;` together with `pub const B = A;`.
    visiting: std.ArrayList([]const u8),

    /// Resolves a `Ref` to a `Target`, following alias chains through
    /// `std.zig`'s own declarations. Returns null when the chain is not
    /// statically resolvable: a missing file, a cycle, a member access on
    /// something that is not a module, or an unknown base identifier.
    /// Allocation failures propagate; they are never collapsed into null.
    fn resolveRef(self: *BuildCtx, ref: Ref) error{OutOfMemory}!?Target {
        if (ref.import_path) |import_path| {
            const tar_path = try std.fs.path.join(self.arena_alloc, &.{ "std", import_path });
            if (findFile(self.files, tar_path) == null) return null;
            const module_path = (try modulePathOf(self.arena_alloc, tar_path)) orelse return null;
            if (ref.fields.len == 0) {
                return .{ .source_file = tar_path, .source_path = module_path, .is_module = true };
            }
            const dotted = (try joinFields(self.arena_alloc, ref.fields)) orelse return null;
            const source_path = try std.fmt.allocPrint(self.arena_alloc, "{s}.{s}", .{ module_path, dotted });
            return .{ .source_file = tar_path, .source_path = source_path, .is_module = false };
        }

        const base = ref.base orelse return null;

        // An alias chain: a `const`/`var` in `std.zig` whose initializer is
        // itself a resolvable alias expression. A base already being
        // resolved is a cycle (`pub const A = B;` with `pub const B = A;`).
        for (self.visiting.items) |name| {
            if (std.mem.eql(u8, name, base)) return null;
        }
        try self.visiting.append(self.arena_alloc, base);
        defer _ = self.visiting.pop();
        for (self.decls.items) |decl| {
            const init = decl.init orelse continue;
            if (!std.mem.eql(u8, decl.name, base)) continue;
            const sub = (try self.resolveRef(init)) orelse return null;
            return try extendTarget(self, sub, ref.fields);
        }

        // Any other declaration of `std.zig` (functions, plain constants,
        // containers): the alias points at the declaration itself.
        for (self.decls.items) |decl| {
            if (!std.mem.eql(u8, decl.name, base)) continue;
            const source_path = try std.fmt.allocPrint(self.arena_alloc, "std.{s}", .{base});
            return .{ .source_file = std_std_zig_path, .source_path = source_path, .is_module = false };
        }
        return null;
    }
};

/// The tar member path of `std.zig`, the only file that contributes export
/// entries. Public so graph assembly classifies std.zig re-exports the same
/// way the export map resolves them.
pub const std_root_path = std_std_zig_path;

const std_std_zig_path = "std/std.zig";

/// Appends dotted member names onto a target's canonical path. Only module
/// targets may be extended; a member of a function or plain constant is not
/// statically resolvable here. Allocation failures propagate.
fn extendTarget(ctx: *BuildCtx, sub: Target, fields: []const []const u8) error{OutOfMemory}!?Target {
    if (fields.len == 0) return sub;
    if (!sub.is_module) return null;
    const dotted = (try joinFields(ctx.arena_alloc, fields)) orelse return null;
    const source_path = try std.fmt.allocPrint(ctx.arena_alloc, "{s}.{s}", .{ sub.source_path, dotted });
    return .{ .source_file = sub.source_file, .source_path = source_path, .is_module = false };
}

fn joinFields(alloc: std.mem.Allocator, fields: []const []const u8) error{OutOfMemory}!?[]const u8 {
    if (fields.len == 0) return "";
    var buf = try std.ArrayList(u8).initCapacity(alloc, 64);
    try buf.appendSlice(alloc, fields[0]);
    for (fields[1..]) |field| {
        try buf.appendSlice(alloc, ".");
        try buf.appendSlice(alloc, field);
    }
    return try buf.toOwnedSlice(alloc);
}

/// The source-relative module path of a tar member: `std/array_list.zig`
/// becomes `std.array_list`, `std/fs/File.zig` becomes `std.fs.File`, and
/// `std/std.zig` itself is the `std` module. Public so the graph assembly
/// can key module nodes by the same identity the export map resolves to.
pub fn modulePathOf(alloc: std.mem.Allocator, tar_path: []const u8) error{OutOfMemory}!?[]const u8 {
    const prefix = "std/";
    if (!std.mem.startsWith(u8, tar_path, prefix)) return null;
    var stem = tar_path[prefix.len..];
    if (!std.mem.endsWith(u8, stem, ".zig")) return null;
    stem = stem[0 .. stem.len - ".zig".len];
    if (std.mem.eql(u8, stem, "std")) return try alloc.dupe(u8, "std");
    const out = try std.fmt.allocPrint(alloc, "std.{s}", .{stem});
    for (out) |*c| {
        if (c.* == '/') c.* = '.';
    }
    return out;
}

fn findFile(files: []const corpus.TarFile, path: []const u8) ?corpus.TarFile {
    for (files) |file| {
        if (std.mem.eql(u8, file.path, path)) return file;
    }
    return null;
}

/// Collects every top-level declaration of `std.zig`, public or not. Public
/// declarations become export entries; all of them may serve as alias bases.
fn collectDecls(ast: *const std.zig.Ast, decls: *std.ArrayList(StdDecl), alloc: std.mem.Allocator) !void {
    for (ast.rootDecls()) |node| {
        switch (ast.nodeTag(node)) {
            .fn_decl, .fn_proto, .fn_proto_multi, .fn_proto_one, .fn_proto_simple => {
                var buffer: [1]std.zig.Ast.Node.Index = undefined;
                const proto = ast.fullFnProto(&buffer, node) orelse continue;
                const name_token = proto.name_token orelse continue;
                const first = proto.firstToken();
                try decls.append(alloc, .{
                    .name = ast.tokenSlice(name_token),
                    .line = lineOf(ast, first),
                    .column = ast.tokenLocation(0, first).column + 1,
                    .public = proto.visib_token != null,
                    .init = null,
                });
            },
            .simple_var_decl, .global_var_decl, .aligned_var_decl => {
                const mut_token = ast.nodeMainToken(node);
                const vis_first = visibilityStart(ast, mut_token);
                const name_token = mut_token + 1;
                if (ast.tokenTag(name_token) != .identifier) continue;
                const init_node: ?std.zig.Ast.Node.Index = switch (ast.nodeTag(node)) {
                    .global_var_decl => ast.globalVarDecl(node).ast.init_node.unwrap(),
                    .simple_var_decl => ast.nodeData(node).opt_node_and_opt_node[1].unwrap(),
                    else => ast.nodeData(node).node_and_opt_node[1].unwrap(), // aligned_var_decl
                };
                try decls.append(alloc, .{
                    .name = ast.tokenSlice(name_token),
                    .line = lineOf(ast, vis_first),
                    .column = ast.tokenLocation(0, vis_first).column + 1,
                    .public = hasPub(ast, mut_token),
                    .init = if (init_node) |init| try extractRef(alloc, ast, init) else null,
                });
            },
            else => continue, // comptime blocks, test blocks, and friends.
        }
    }
}

/// The visibility keywords that may precede a declaration, mirroring the
/// scanner in `ast.zig`; `std.zig` only ever uses `pub` at declaration sites.
fn isVisibilityKeyword(tag: std.zig.Token.Tag) bool {
    return switch (tag) {
        .keyword_pub, .keyword_export, .keyword_extern, .keyword_threadlocal, .keyword_comptime => true,
        else => false,
    };
}

fn visibilityStart(ast: *const std.zig.Ast, token: std.zig.Ast.TokenIndex) std.zig.Ast.TokenIndex {
    var i = token;
    while (i > 0 and isVisibilityKeyword(ast.tokenTag(i - 1))) i -= 1;
    return i;
}

fn hasPub(ast: *const std.zig.Ast, token: std.zig.Ast.TokenIndex) bool {
    var i = visibilityStart(ast, token);
    while (i < token) : (i += 1) {
        if (ast.tokenTag(i) == .keyword_pub) return true;
    }
    return false;
}

fn lineOf(ast: *const std.zig.Ast, token: std.zig.Ast.TokenIndex) usize {
    // `tokenLocation` is 0-based; declarations report 1-based lines.
    return ast.tokenLocation(0, token).line + 1;
}

/// Recognizes the statically resolvable alias expressions of `std.zig`:
/// `@import("file")`, `identifier`, and dotted chains over either. Anything
/// else (containers, if-expressions, calls, ...) is not an alias and yields
/// null; allocation failures propagate instead of collapsing into null. The
/// returned slices borrow the source buffer.
fn extractRef(alloc: std.mem.Allocator, ast: *const std.zig.Ast, node: std.zig.Ast.Node.Index) error{OutOfMemory}!?Ref {
    return switch (ast.nodeTag(node)) {
        .builtin_call_two, .builtin_call_two_comma => blk: {
            // Only `@import` of a single string literal is an alias target.
            const main = ast.nodeMainToken(node);
            if (ast.tokenTag(main) != .builtin) break :blk null;
            if (!std.mem.eql(u8, ast.tokenSlice(main), "@import")) break :blk null;
            const args = ast.nodeData(node).opt_node_and_opt_node;
            const path_node = args[0].unwrap() orelse break :blk null;
            if (args[1].unwrap() != null) break :blk null;
            if (ast.nodeTag(path_node) != .string_literal) break :blk null;
            const quoted = ast.tokenSlice(ast.firstToken(path_node));
            if (quoted.len < 2 or quoted[0] != '"' or quoted[quoted.len - 1] != '"') break :blk null;
            break :blk Ref{ .import_path = quoted[1 .. quoted.len - 1] };
        },
        .field_access => blk: {
            const data = ast.nodeData(node);
            const base = (try extractRef(alloc, ast, data.node_and_token[0])) orelse break :blk null;
            const field_token = data.node_and_token[1];
            if (ast.tokenTag(field_token) != .identifier) break :blk null;
            // Append the field name to the base's chain; every intermediate
            // slice lives in the build arena, which outlives the resolution.
            const field = ast.tokenSlice(field_token);
            const fields = try alloc.alloc([]const u8, base.fields.len + 1);
            @memcpy(fields[0..base.fields.len], base.fields);
            fields[base.fields.len] = field;
            break :blk Ref{
                .import_path = base.import_path,
                .base = base.base,
                .fields = fields,
            };
        },
        .identifier => Ref{ .base = ast.tokenSlice(ast.firstToken(node)) },
        else => null,
    };
}

/// Builds the export map from the std source archive's file list. Only
/// `std/std.zig` contributes entries; the other files decide whether an
/// imported target exists. Entries are sorted by alias; every alias
/// collision is recorded in `collisions` and every unresolvable public
/// export in `unresolved`. Allocation failures propagate as
/// `error.OutOfMemory` rather than yielding a silently incomplete map.
pub fn build(allocator: std.mem.Allocator, files: []const corpus.TarFile) !ExportMap {
    // `scratch` outlives `build`: it backs the extended paths `resolve`
    // returns, so it is heap-allocated (a stack arena would leave
    // `scratch_alloc` dangling when `build` returns). `arena` holds every
    // intermediate string and dies here.
    const scratch = try allocator.create(std.heap.ArenaAllocator);
    errdefer allocator.destroy(scratch);
    scratch.* = std.heap.ArenaAllocator.init(allocator);
    errdefer scratch.deinit();
    const scratch_alloc = scratch.allocator();
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const arena_alloc = arena.allocator();

    const std_root = findFile(files, std_std_zig_path) orelse return error.MissingStdRoot;

    // `std.zig` must parse cleanly; a map over recovered syntax would be
    // invented structure.
    const source_buf = try arena_alloc.allocSentinel(u8, std_root.data.len, 0);
    @memcpy(source_buf, std_root.data);
    var root_ast = try std.zig.Ast.parse(arena_alloc, source_buf, .{});
    // The tree is released before the arena dies; the flag keeps the errdefer
    // from double-freeing after that point.
    var ast_released = false;
    defer if (!ast_released) root_ast.deinit(arena_alloc);
    if (root_ast.errors.len != 0) return error.StdParseFailed;

    var ctx = BuildCtx{
        .arena_alloc = arena_alloc,
        .files = files,
        .decls = .empty,
        .visiting = .empty,
    };
    try collectDecls(&root_ast, &ctx.decls, arena_alloc);

    // Pass 2: one entry per public declaration. An alias whose chain is not
    // statically resolvable contributes no entry but is recorded in the
    // unresolved channel; a declaration that is not an alias at all is
    // exported at its own canonical path.
    var rows: std.ArrayList(EntryRow) = .empty;
    errdefer rows.deinit(arena_alloc);
    var unresolved: std.ArrayList(scanner.Diagnostic) = .empty;
    errdefer {
        for (unresolved.items) |diagnostic| arena_alloc.free(diagnostic.message);
        unresolved.deinit(arena_alloc);
    }
    for (ctx.decls.items) |decl| {
        if (!decl.public) continue;
        var target: ?Target = null;
        if (decl.init) |ref| {
            target = try ctx.resolveRef(ref);
            if (target == null) {
                // The alias chain did not resolve: no entry, but the skip is
                // recorded so it is never silent.
                try recordUnresolved(arena_alloc, &unresolved, decl);
                continue;
            }
        } else {
            const source_path = try std.fmt.allocPrint(arena_alloc, "std.{s}", .{decl.name});
            target = .{ .source_file = std_std_zig_path, .source_path = source_path, .is_module = false };
        }
        const t = target.?;
        const alias = try std.fmt.allocPrint(arena_alloc, "std.{s}", .{decl.name});
        try rows.append(arena_alloc, .{
            .exp = .{ .alias = alias, .source_file = t.source_file, .source_path = t.source_path },
            .line = decl.line,
            .column = decl.column,
        });
    }

    // Deterministic order: entries sorted by alias bytes.
    std.mem.sort(EntryRow, rows.items, {}, aliasLess);

    // Pass 3: collisions, in sorted-alias order so they are deterministic.
    // Duplicate alias keys are collapsed first (one finding per collapsed
    // duplicate), then maximal groups of aliases sharing one target are
    // recorded (one finding per group, not per pairwise permutation).
    const collisions: []scanner.Diagnostic = try collapseDuplicateAliases(arena_alloc, &rows);
    errdefer {
        for (collisions) |collision| arena_alloc.free(collision.message);
        arena_alloc.free(collisions);
    }
    const group_findings = try recordTargetGroups(arena_alloc, rows.items);
    errdefer {
        for (group_findings) |finding| arena_alloc.free(finding.message);
        arena_alloc.free(group_findings);
    }

    // Materialize: every string the map owns is duplicated into the caller's
    // allocator, so the arena can die with `build`.
    var entries: std.ArrayList(Export) = .empty;
    errdefer {
        for (entries.items) |entry| {
            allocator.free(entry.alias);
            allocator.free(entry.source_file);
            allocator.free(entry.source_path);
        }
        entries.deinit(allocator);
    }
    // The owned string is allocated before the append; if the append itself
    // fails, the string must come back (a `try list.append(a, try make())`
    // would leak `make`'s result when `append` fails).
    for (rows.items) |row| {
        const entry = try dupeExport(allocator, row);
        errdefer {
            allocator.free(entry.alias);
            allocator.free(entry.source_file);
            allocator.free(entry.source_path);
        }
        try entries.append(allocator, entry);
    }
    var collision_msgs: std.ArrayList(scanner.Diagnostic) = .empty;
    errdefer {
        for (collision_msgs.items) |c| allocator.free(c.message);
        collision_msgs.deinit(allocator);
    }
    for (collisions) |collision| {
        const diagnostic = try dupeDiagnostic(allocator, collision);
        errdefer allocator.free(diagnostic.message);
        try collision_msgs.append(allocator, diagnostic);
    }
    for (group_findings) |finding| {
        const diagnostic = try dupeDiagnostic(allocator, finding);
        errdefer allocator.free(diagnostic.message);
        try collision_msgs.append(allocator, diagnostic);
    }
    var unresolved_msgs: std.ArrayList(scanner.Diagnostic) = .empty;
    errdefer {
        for (unresolved_msgs.items) |d| allocator.free(d.message);
        unresolved_msgs.deinit(allocator);
    }
    for (unresolved.items) |diagnostic| {
        const owned = try dupeDiagnostic(allocator, diagnostic);
        errdefer allocator.free(owned.message);
        try unresolved_msgs.append(allocator, owned);
    }

    // Each transfer takes ownership of a list; if a later transfer fails,
    // the already-transferred slices must come back, so every transfer gets
    // an errdefer of its own.
    const owned_entries = try entries.toOwnedSlice(allocator);
    errdefer {
        for (owned_entries) |entry| {
            allocator.free(entry.alias);
            allocator.free(entry.source_file);
            allocator.free(entry.source_path);
        }
        allocator.free(owned_entries);
    }
    const owned_collisions = try collision_msgs.toOwnedSlice(allocator);
    errdefer {
        for (owned_collisions) |collision| allocator.free(collision.message);
        allocator.free(owned_collisions);
    }
    const owned_unresolved = try unresolved_msgs.toOwnedSlice(allocator);
    // Release the parse tree and the intermediate arena before returning;
    // nothing can fail after this point.
    ast_released = true;
    root_ast.deinit(arena_alloc);
    arena.deinit();
    return .{
        .allocator = allocator,
        .entries = owned_entries,
        .collisions = owned_collisions,
        .unresolved = owned_unresolved,
        .scratch = scratch,
        .scratch_alloc = scratch_alloc,
        .scratch_ooms = std.atomic.Value(u64).init(0),
    };
}

/// Records a public `std.zig` declaration whose alias chain did not resolve
/// statically. The export gets no entry; this diagnostic keeps the fact from
/// being silent.
fn recordUnresolved(
    alloc: std.mem.Allocator,
    unresolved: *std.ArrayList(scanner.Diagnostic),
    decl: StdDecl,
) !void {
    const message = try std.fmt.allocPrint(
        alloc,
        "unresolved export alias 'std.{s}': the alias chain does not resolve statically",
        .{decl.name},
    );
    errdefer alloc.free(message);
    try unresolved.append(alloc, .{
        .message = message,
        .line = decl.line,
        .column = decl.column,
    });
}

/// Collapses duplicate alias keys from alias-sorted rows: when one alias is
/// claimed by two declarations, the deterministic winner is kept (duplicate
/// aliases tie on rank, so the lexicographic `source_path` decides), the
/// loser is dropped from `rows`, and one diagnostic is recorded per dropped
/// duplicate. Testable on synthetic rows.
fn collapseDuplicateAliases(
    alloc: std.mem.Allocator,
    rows: *std.ArrayList(EntryRow),
) ![]scanner.Diagnostic {
    var diagnostics: std.ArrayList(scanner.Diagnostic) = .empty;
    errdefer {
        for (diagnostics.items) |diagnostic| alloc.free(diagnostic.message);
        diagnostics.deinit(alloc);
    }
    var i: usize = 0;
    while (i + 1 < rows.items.len) {
        if (!std.mem.eql(u8, rows.items[i].exp.alias, rows.items[i + 1].exp.alias)) {
            i += 1;
            continue;
        }
        const first = rows.items[i];
        const second = rows.items[i + 1];
        const first_wins = std.mem.order(u8, first.exp.source_path, second.exp.source_path) != .gt;
        const kept = if (first_wins) first else second;
        const dropped = if (first_wins) second else first;
        const message = try std.fmt.allocPrint(
            alloc,
            "export alias collision: alias '{s}' maps to both '{s}' and '{s}'; kept '{s}'",
            .{ kept.exp.alias, kept.exp.source_path, dropped.exp.source_path, kept.exp.source_path },
        );
        errdefer alloc.free(message);
        try diagnostics.append(alloc, .{
            .message = message,
            .line = dropped.line,
            .column = dropped.column,
        });
        // The rows are sorted, so both duplicates sit next to each other;
        // remove whichever one lost.
        _ = rows.orderedRemove(if (first_wins) i + 1 else i);
    }
    return diagnostics.toOwnedSlice(alloc);
}

/// Records many-to-one collisions from alias-sorted rows: one diagnostic per
/// maximal group of aliases sharing a target, naming every conflicting alias
/// and the deterministic winner (shortest alias, then lexicographic). A
/// 3-alias group is one finding, not three pairwise permutations. Testable
/// on synthetic rows.
fn recordTargetGroups(
    alloc: std.mem.Allocator,
    rows: []const EntryRow,
) ![]scanner.Diagnostic {
    var diagnostics: std.ArrayList(scanner.Diagnostic) = .empty;
    errdefer {
        for (diagnostics.items) |diagnostic| alloc.free(diagnostic.message);
        diagnostics.deinit(alloc);
    }
    const consumed = try alloc.alloc(bool, rows.len);
    errdefer alloc.free(consumed);
    @memset(consumed, false);
    for (rows, 0..) |row, i| {
        if (consumed[i]) continue;
        var members: std.ArrayList(usize) = .empty;
        defer members.deinit(alloc);
        try members.append(alloc, i);
        for (i + 1..rows.len) |j| {
            if (consumed[j]) continue;
            if (std.mem.eql(u8, rows[j].exp.source_file, row.exp.source_file) and
                std.mem.eql(u8, rows[j].exp.source_path, row.exp.source_path))
            {
                try members.append(alloc, j);
            }
        }
        if (members.items.len < 2) continue;
        // Every member belongs to this group now; never revisit them.
        for (members.items) |member| consumed[member] = true;

        var winner = members.items[0];
        for (members.items[1..]) |j| {
            if (aliasPrecedes(rows[j].exp.alias, rows[winner].exp.alias)) winner = j;
        }

        // One finding for the whole group: "'A' and 'B' both resolve to
        // 'T'; kept 'A'" for a pair, "'A', 'B', 'C' all resolve ..." beyond.
        var message: std.ArrayList(u8) = .empty;
        errdefer message.deinit(alloc);
        try message.appendSlice(alloc, "export alias collision: ");
        for (members.items, 0..) |member, idx| {
            if (idx != 0) {
                try message.appendSlice(alloc, if (members.items.len == 2 and idx == 1) " and " else ", ");
            }
            try message.append(alloc, '\'');
            try message.appendSlice(alloc, rows[member].exp.alias);
            try message.append(alloc, '\'');
        }
        try message.appendSlice(alloc, if (members.items.len == 2) " both resolve to '" else " all resolve to '");
        try message.appendSlice(alloc, row.exp.source_path);
        try message.appendSlice(alloc, "'; kept '");
        try message.appendSlice(alloc, rows[winner].exp.alias);
        try message.appendSlice(alloc, "'");
        const owned_message = try message.toOwnedSlice(alloc);
        errdefer alloc.free(owned_message);
        try diagnostics.append(alloc, .{
            .message = owned_message,
            .line = rows[winner].line,
            .column = rows[winner].column,
        });
    }
    const result = try diagnostics.toOwnedSlice(alloc);
    alloc.free(consumed);
    return result;
}

fn aliasLess(_: void, a: EntryRow, b: EntryRow) bool {
    return std.mem.order(u8, a.exp.alias, b.exp.alias) == .lt;
}

/// Duplicates an export row into caller-owned strings; if any step fails,
/// the strings allocated so far are released before the error propagates.
fn dupeExport(allocator: std.mem.Allocator, row: EntryRow) !Export {
    const alias = try allocator.dupe(u8, row.exp.alias);
    errdefer allocator.free(alias);
    const source_file = try allocator.dupe(u8, row.exp.source_file);
    errdefer allocator.free(source_file);
    const source_path = try allocator.dupe(u8, row.exp.source_path);
    return .{ .alias = alias, .source_file = source_file, .source_path = source_path };
}

/// The diagnostic twin of `dupeExport`.
fn dupeDiagnostic(allocator: std.mem.Allocator, collision: scanner.Diagnostic) !scanner.Diagnostic {
    const message = try allocator.dupe(u8, collision.message);
    errdefer allocator.free(message);
    return .{ .message = message, .line = collision.line, .column = collision.column };
}

/// Collision resolution: the shortest alias wins, ties broken
/// lexicographically.
fn aliasPrecedes(candidate: []const u8, incumbent: []const u8) bool {
    if (candidate.len != incumbent.len) return candidate.len < incumbent.len;
    return std.mem.order(u8, candidate, incumbent) == .lt;
}

/// Package-level convenience for `ExportMap.resolve`.
pub fn resolve(map: *const ExportMap, path: []const u8) ?Export {
    return map.resolve(path);
}

// Tests below. The two brief tests come first (verbatim except that `map` is
// `var`, because `deinit` takes a mutable receiver); the rest pin the alias,
// chain, collision, unresolved-channel, and module-path rules the export map
// depends on.
const testing = std.testing;

const fixture_std_zig =
    \\const array_list = @import("array_list.zig");
    \\const hash_map = @import("hash_map.zig");
    \\
    \\pub const ArrayList = array_list.ArrayList;
    \\pub const ArrayListAligned = array_list.Aligned;
    \\pub const ArrayListAlignedUnmanaged = array_list.Aligned;
    \\pub const ArrayListUnmanaged = ArrayList;
    \\pub const HashMap = hash_map.HashMap;
    \\pub const Io = @import("Io.zig");
    \\pub const fs = @import("fs.zig");
    \\pub const File = @import("fs/File.zig").File;
    \\pub const ChainA = ChainB;
    \\const ChainB = array_list.Aligned;
    \\
    \\pub fn helper() void {}
    \\pub const Direct = struct {
    \\    pub const Inner = u32;
    \\};
;

const fixture_files = [_]corpus.TarFile{
    .{ .path = "std/std.zig", .data = fixture_std_zig },
    .{ .path = "std/array_list.zig", .data = "pub const ArrayList = struct {};\npub const Aligned = struct {};\n" },
    .{ .path = "std/hash_map.zig", .data = "pub const HashMap = struct {};\n" },
    .{ .path = "std/Io.zig", .data = "pub const Threaded = struct {};\n" },
    .{ .path = "std/fs.zig", .data = "pub const Dir = struct {};\n" },
    .{ .path = "std/fs/File.zig", .data = "pub const File = struct {};\n" },
};

fn fixtureExportMap(allocator: std.mem.Allocator) !ExportMap {
    return try build(allocator, &fixture_files);
}

test "ArrayList resolves to array_list" {
    var map = try fixtureExportMap(std.testing.allocator);
    defer map.deinit();
    const e = map.resolve("std.ArrayList").?;
    try std.testing.expectEqualStrings("std/array_list.zig", e.source_file);
    try std.testing.expectEqualStrings("std.array_list.ArrayList", e.source_path);
}

test "collisions are visible" {
    var map = try fixtureExportMap(std.testing.allocator);
    defer map.deinit();
    try std.testing.expect(map.collisions.len > 0);
}

test "module re-export records file and module path" {
    var map = try fixtureExportMap(std.testing.allocator);
    defer map.deinit();
    const e = map.resolve("std.Io").?;
    try std.testing.expectEqualStrings("std/Io.zig", e.source_file);
    try std.testing.expectEqualStrings("std.Io", e.source_path);
}

test "import path with a subdirectory resolves through the file" {
    var map = try fixtureExportMap(std.testing.allocator);
    defer map.deinit();
    const e = map.resolve("std.File").?;
    try std.testing.expectEqualStrings("std/fs/File.zig", e.source_file);
    try std.testing.expectEqualStrings("std.fs.File.File", e.source_path);
}

test "alias chains resolve through private aliases" {
    var map = try fixtureExportMap(std.testing.allocator);
    defer map.deinit();
    const e = map.resolve("std.ChainA").?;
    try std.testing.expectEqualStrings("std/array_list.zig", e.source_file);
    try std.testing.expectEqualStrings("std.array_list.Aligned", e.source_path);
}

test "alias to a std.zig declaration follows the target" {
    var map = try fixtureExportMap(std.testing.allocator);
    defer map.deinit();
    const e = map.resolve("std.ArrayListUnmanaged").?;
    try std.testing.expectEqualStrings("std/array_list.zig", e.source_file);
    try std.testing.expectEqualStrings("std.array_list.ArrayList", e.source_path);
}

test "functions declared in std.zig resolve to std.zig" {
    var map = try fixtureExportMap(std.testing.allocator);
    defer map.deinit();
    const e = map.resolve("std.helper").?;
    try std.testing.expectEqualStrings("std/std.zig", e.source_file);
    try std.testing.expectEqualStrings("std.helper", e.source_path);
}

test "member paths extend module exports" {
    var map = try fixtureExportMap(std.testing.allocator);
    defer map.deinit();
    const file = map.resolve("std.fs.File").?;
    try std.testing.expectEqualStrings("std/fs.zig", file.source_file);
    try std.testing.expectEqualStrings("std.fs.File", file.source_path);

    const threaded = map.resolve("std.Io.Threaded").?;
    try std.testing.expectEqualStrings("std/Io.zig", threaded.source_file);
    try std.testing.expectEqualStrings("std.Io.Threaded", threaded.source_path);
}

test "unknown paths resolve to null" {
    var map = try fixtureExportMap(std.testing.allocator);
    defer map.deinit();
    try std.testing.expect(map.resolve("std.Nope") == null);
    try std.testing.expect(map.resolve("array_list.ArrayList") == null);
    // No resolve call hit a scratch OOM during this test.
    try std.testing.expectEqual(@as(u64, 0), map.scratchOomCount());
}

test "entries are deterministic across builds" {
    var first = try fixtureExportMap(std.testing.allocator);
    defer first.deinit();
    var second = try fixtureExportMap(std.testing.allocator);
    defer second.deinit();
    try std.testing.expectEqualDeep(first.entries, second.entries);
    try std.testing.expectEqualDeep(first.collisions, second.collisions);
    try std.testing.expectEqualDeep(first.unresolved, second.unresolved);
}

test "a file list without std.zig is an error" {
    const files = [_]corpus.TarFile{
        .{ .path = "std/array_list.zig", .data = "pub const x = 1;\n" },
    };
    try std.testing.expectError(
        error.MissingStdRoot,
        build(testing.allocator, &files),
    );
}

test "std.zig parse failure is an error" {
    // A map over recovered syntax would be invented structure.
    const files = [_]corpus.TarFile{
        .{ .path = "std/std.zig", .data = "pub const broken( {" },
    };
    try std.testing.expectError(error.StdParseFailed, build(testing.allocator, &files));
}

test "allocation failures propagate instead of hiding behind nulls" {
    // Pins the first allocation site; the counting-allocator test below
    // pins every later one.
    const files = [_]corpus.TarFile{
        .{ .path = "std/std.zig", .data = fixture_std_zig },
    };
    try std.testing.expectError(error.OutOfMemory, build(std.testing.failing_allocator, &files));
}

/// An allocator that delegates to a child but fails with `error.OutOfMemory`
/// once `limit` allocations have succeeded. Used to pin that every `build`
/// allocation site propagates OOM: for each `limit` below the total
/// allocation count, `build` must fail rather than yield a silently
/// incomplete map.
const FailAfterN = struct {
    child: std.mem.Allocator,
    limit: usize,
    count: usize = 0,

    pub fn allocator(self: *FailAfterN) std.mem.Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = allocFn,
            .resize = resizeFn,
            .remap = remapFn,
            .free = freeFn,
        } };
    }

    fn allocFn(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *FailAfterN = @ptrCast(@alignCast(ptr));
        if (self.count >= self.limit) return null;
        self.count += 1;
        return self.child.rawAlloc(len, alignment, ret_addr);
    }

    fn resizeFn(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
        const self: *FailAfterN = @ptrCast(@alignCast(ptr));
        return self.child.rawResize(memory, alignment, new_len, ret_addr);
    }

    fn remapFn(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
        const self: *FailAfterN = @ptrCast(@alignCast(ptr));
        return self.child.rawRemap(memory, alignment, new_len, ret_addr);
    }

    fn freeFn(ptr: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        const self: *FailAfterN = @ptrCast(@alignCast(ptr));
        self.child.rawFree(memory, alignment, ret_addr);
    }
};

test "OOM at any allocation point fails the build, never a partial map" {
    // Count the allocations of a successful build first; the sequence is
    // deterministic, so every replay below sees the same order.
    var probe = FailAfterN{ .child = testing.allocator, .limit = std.math.maxInt(usize) };
    var probe_map = try build(probe.allocator(), &fixture_files);
    probe_map.deinit();
    const total = probe.count;
    try std.testing.expect(total > 0);

    // Every failure point must surface as error.OutOfMemory: no allocation
    // site may swallow OOM into a skipped export or a successful map.
    var n: usize = 1;
    while (n < total) : (n += 1) {
        var fail_after = FailAfterN{ .child = testing.allocator, .limit = n };
        try std.testing.expectError(
            error.OutOfMemory,
            build(fail_after.allocator(), &fixture_files),
        );
    }

    // With every allocation allowed, the build succeeds.
    var succeed = FailAfterN{ .child = testing.allocator, .limit = total };
    var map = try build(succeed.allocator(), &fixture_files);
    map.deinit();
}

test "unresolved export aliases are recorded, not silent" {
    // A missing import target, an unknown base identifier, and an alias
    // cycle must surface as diagnostics; only the resolvable export stays.
    const src =
        \\pub const Missing = @import("no_such_file.zig");
        \\pub const UnknownBase = nonexistent.Base;
        \\pub const CycleA = CycleB;
        \\pub const CycleB = CycleA;
        \\pub const good = @import("array_list.zig");
    ;
    const files = [_]corpus.TarFile{
        .{ .path = "std/std.zig", .data = src },
        .{ .path = "std/array_list.zig", .data = "pub const x = 1;\n" },
    };
    var map = try build(testing.allocator, &files);
    defer map.deinit();
    try std.testing.expectEqual(@as(usize, 4), map.unresolved.len);
    try std.testing.expectEqual(@as(usize, 1), map.entries.len);
    try std.testing.expectEqualStrings("std.good", map.entries[0].alias);
    try std.testing.expect(map.resolve("std.Missing") == null);
}

test "collision helper: one finding per alias group, not per permutation" {
    // Three aliases sharing one target form a single group: one finding that
    // names every conflicting alias, not three pairwise permutations.
    const rows = [_]EntryRow{
        .{ .exp = .{ .alias = "std.Aaa", .source_file = "std/f.zig", .source_path = "std.f.Shared" }, .line = 1, .column = 1 },
        .{ .exp = .{ .alias = "std.Bbb", .source_file = "std/f.zig", .source_path = "std.f.Shared" }, .line = 2, .column = 1 },
        .{ .exp = .{ .alias = "std.Ccc", .source_file = "std/f.zig", .source_path = "std.f.Shared" }, .line = 3, .column = 1 },
        .{ .exp = .{ .alias = "std.Unique", .source_file = "std/f.zig", .source_path = "std.f.Unique" }, .line = 4, .column = 1 },
    };
    const diags = try recordTargetGroups(testing.allocator, &rows);
    defer {
        for (diags) |d| testing.allocator.free(d.message);
        testing.allocator.free(diags);
    }
    try std.testing.expectEqual(@as(usize, 1), diags.len);
    try std.testing.expect(std.mem.indexOf(u8, diags[0].message, "std.Aaa") != null);
    try std.testing.expect(std.mem.indexOf(u8, diags[0].message, "std.Bbb") != null);
    try std.testing.expect(std.mem.indexOf(u8, diags[0].message, "std.Ccc") != null);
    try std.testing.expect(std.mem.indexOf(u8, diags[0].message, "kept 'std.Aaa'") != null);
}

test "collision helper: duplicate aliases collapse to the deterministic winner" {
    const rows = [_]EntryRow{
        .{ .exp = .{ .alias = "std.X", .source_file = "std/f.zig", .source_path = "std.b.Target" }, .line = 1, .column = 1 },
        .{ .exp = .{ .alias = "std.X", .source_file = "std/f.zig", .source_path = "std.a.Target" }, .line = 2, .column = 1 },
    };
    var list: std.ArrayList(EntryRow) = .empty;
    defer list.deinit(testing.allocator);
    for (rows) |row| try list.append(testing.allocator, row);
    const diags = try collapseDuplicateAliases(testing.allocator, &list);
    defer {
        for (diags) |d| testing.allocator.free(d.message);
        testing.allocator.free(diags);
    }
    try std.testing.expectEqual(@as(usize, 1), diags.len);
    try std.testing.expectEqual(@as(usize, 1), list.items.len);
    // The duplicate aliases tie on rank, so the lexicographic path wins.
    try std.testing.expectEqualStrings("std.a.Target", list.items[0].exp.source_path);
}

test "corpus-wide: known std aliases resolve to real source files" {
    var c = try corpus.load("vendor/zig-0.17.1", testing.allocator);
    defer c.deinit();
    const files = try corpus.listStdTar(c.std_tar, testing.allocator);
    defer {
        corpus.freeTarFiles(testing.allocator, files);
        testing.allocator.free(files);
    }

    var map = try build(testing.allocator, files);
    defer map.deinit();

    const array_list = map.resolve("std.ArrayList").?;
    try std.testing.expectEqualStrings("std/std.zig", array_list.source_file);
    try std.testing.expectEqualStrings("std.ArrayList", array_list.source_path);

    const hash_map = map.resolve("std.HashMap").?;
    try std.testing.expectEqualStrings("std/hash_map.zig", hash_map.source_file);
    try std.testing.expectEqualStrings("std.hash_map.HashMap", hash_map.source_path);

    const io = map.resolve("std.Io").?;
    try std.testing.expectEqualStrings("std/Io.zig", io.source_file);
    try std.testing.expectEqualStrings("std.Io", io.source_path);

    const fs_file = map.resolve("std.fs.File").?;
    try std.testing.expectEqualStrings("std/fs.zig", fs_file.source_file);
    try std.testing.expectEqualStrings("std.fs.File", fs_file.source_path);

    // The real std.zig aliases the same declaration under several names.
    try std.testing.expect(map.collisions.len > 0);
}

test "corpus-wide: every entry points at a corpus file with a std module path" {
    var c = try corpus.load("vendor/zig-0.17.1", testing.allocator);
    defer c.deinit();
    const files = try corpus.listStdTar(c.std_tar, testing.allocator);
    defer {
        corpus.freeTarFiles(testing.allocator, files);
        testing.allocator.free(files);
    }

    var map = try build(testing.allocator, files);
    defer map.deinit();

    for (map.entries) |entry| {
        try std.testing.expect(std.mem.startsWith(u8, entry.alias, "std."));
        try std.testing.expect(std.mem.startsWith(u8, entry.source_path, "std."));
        var found = false;
        for (files) |file| {
            if (std.mem.eql(u8, file.path, entry.source_file)) {
                found = true;
                break;
            }
        }
        if (!found) {
            std.debug.print("entry {s} points at missing file {s}\n", .{ entry.alias, entry.source_file });
        }
        try std.testing.expect(found);
    }

    // Every top-level public declaration of the real std.zig is exported,
    // and nothing was silently skipped as unresolvable.
    try std.testing.expectEqual(@as(usize, 92), map.entries.len);
    try std.testing.expectEqual(@as(usize, 0), map.unresolved.len);
}
