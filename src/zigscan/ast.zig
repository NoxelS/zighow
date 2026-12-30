//! Declaration extraction over real Zig source with `std.zig.Ast`.
//!
//! Every declaration is captured as an exact source span: no invented
//! structure, no recovered fragments. A file that fails to parse contributes
//! diagnostics and zero declarations, never partial nodes.

const std = @import("std");
// Provided as named module imports by build.zig: this file lives in a
// subdirectory, so relative imports would leave the module's root.
const corpus = @import("corpus");
const build_options = @import("build_options");

/// What kind of declaration a `Decl` describes. `usingnamespace` and `alias`
/// exist for graph completeness; the 0.17.1 grammar produces neither as a
/// standalone declaration, so the scanner never emits them.
pub const DeclKind = enum {
    function,
    constant,
    variable,
    struct_,
    enum_,
    union_,
    /// `opaque` and `test` are Zig keywords, so the literals are quoted.
    @"opaque",
    usingnamespace,
    error_set,
    field,
    enum_tag,
    error_member,
    @"test",
    alias,
};

/// One declaration. Text slices alias the sentinel-terminated source buffer
/// owned by the enclosing `ScanResult`; `docs` is owned by it as well.
pub const Decl = struct {
    name: []const u8,
    kind: DeclKind,
    /// Dotted path of the enclosing containers, empty at file scope.
    container_path: []const u8,
    /// Exact source span of the declaration signature; for declarations with
    /// a body (functions, containers, tests) the body is excluded.
    signature_text: []const u8,
    /// Contiguous doc comments directly above the declaration, markers and
    /// surrounding whitespace stripped, lines joined with newlines.
    docs: []const u8,
    /// 1-based line of the declaration's first token.
    line: usize,
    /// True when the declaration carries an explicit `pub` token.
    public: bool,
    children: []Decl,
};

/// Something the scanner noticed but that is not a parse failure: an
/// unsupported declaration tag, a declaration without a usable name.
/// Diagnostics are the "unexplained" channel: `-Dstrict` makes them fatal.
pub const Diagnostic = struct {
    message: []const u8,
    line: usize,
    column: usize,
};

/// A declaration position the scanner deliberately skipped. Exclusions are
/// documented behavior, so strict mode tolerates them; anything the scanner
/// cannot explain arrives as a `Diagnostic` instead.
pub const ExclusionReason = enum {
    /// A `comptime { ... }` block executes at compile time; it is not a
    /// declaration.
    comptime_block,
    /// An element of a tuple-like struct (`struct { u32, u8 }`); an unnamed
    /// type entry, not a declaration.
    tuple_element,
};

pub const Exclusion = struct {
    reason: ExclusionReason,
    line: usize,
    column: usize,
};

/// The outcome of scanning one source file. Owns `decls`, `diagnostics`, all
/// `docs` strings, and the sentinel-terminated copy of the source every text
/// slice aliases.
pub const ScanResult = struct {
    allocator: std.mem.Allocator,
    decls: []Decl,
    diagnostics: []Diagnostic,
    /// Declaration positions deliberately skipped, with their reason.
    exclusions: []Exclusion,
    /// Number of `std.zig.Ast` parse errors; nonzero means `decls` is empty.
    errors: usize,
    source: [:0]const u8,

    pub fn deinit(self: *ScanResult) void {
        freeDeclTree(self.allocator, self.decls);
        self.allocator.free(self.decls);
        for (self.diagnostics) |d| self.allocator.free(d.message);
        self.allocator.free(self.diagnostics);
        self.allocator.free(self.exclusions);
        self.allocator.free(self.source);
        self.* = undefined;
    }

    /// Depth-first search over declarations and their children by name.
    pub fn find(self: *const ScanResult, name: []const u8) ?*const Decl {
        return findIn(self.decls, name);
    }
};

fn findIn(decls: []const Decl, name: []const u8) ?*const Decl {
    for (decls) |*decl| {
        if (std.mem.eql(u8, decl.name, name)) return decl;
        if (findIn(decl.children, name)) |found| return found;
    }
    return null;
}

const decl_kind_count = @typeInfo(DeclKind).@"enum".field_names.len;

/// Aggregate declaration counts over a whole tree, for the corpus census.
pub const DeclCounts = struct {
    /// Every declaration node, root and nested.
    total: u32 = 0,
    /// Top-level declaration nodes only.
    roots: u32 = 0,
    /// Indexed by `@intFromEnum(DeclKind)`.
    by_kind: [decl_kind_count]u32 = std.mem.zeroes([decl_kind_count]u32),

    pub fn kindCount(self: DeclCounts, kind: DeclKind) u32 {
        return self.by_kind[@backingInt(kind)];
    }

    pub fn add(self: *DeclCounts, other: DeclCounts) void {
        self.total += other.total;
        self.roots += other.roots;
        for (&self.by_kind, other.by_kind) |*dst, src| dst.* += src;
    }
};

/// Counts a declaration tree the way the census does: `roots` counts the
/// top-level nodes, `total` and `by_kind` count every nested node too.
pub fn countDecls(decls: []const Decl) DeclCounts {
    var counts = DeclCounts{};
    countInto(decls, true, &counts);
    return counts;
}

fn countInto(decls: []const Decl, is_root: bool, counts: *DeclCounts) void {
    for (decls) |decl| {
        counts.total += 1;
        counts.by_kind[@backingInt(decl.kind)] += 1;
        if (is_root) counts.roots += 1;
        countInto(decl.children, false, counts);
    }
}

fn freeDeclTree(allocator: std.mem.Allocator, decls: []Decl) void {
    for (decls) |*decl| {
        if (decl.docs.len != 0) allocator.free(decl.docs);
        if (decl.container_path.len != 0) allocator.free(decl.container_path);
        freeDeclTree(allocator, decl.children);
        allocator.free(decl.children);
    }
}

/// Parses `source` and extracts its declarations. `file_path` names the
/// scanned file for callers that report results; diagnostics themselves do
/// not embed it. The source is copied into an owned buffer, so the caller's
/// slice may be freed immediately.
pub fn scanSource(allocator: std.mem.Allocator, source: []const u8, file_path: []const u8) !ScanResult {
    _ = file_path;

    // `std.zig.Ast.parse` needs a sentinel-terminated buffer it may keep;
    // every text slice in the result aliases this copy.
    const source_buf = try allocator.allocSentinel(u8, source.len, 0);
    @memcpy(source_buf, source);
    errdefer allocator.free(source_buf);

    var ast = try std.zig.Ast.parse(allocator, source_buf, .{});
    // The tree is only needed during extraction; every text slice in the
    // result aliases `source_buf`, so the tree is released before returning.
    // `ast_freed` keeps the errdefer from double-freeing after that point.
    var ast_freed = false;
    errdefer if (!ast_freed) ast.deinit(allocator);

    var diagnostics: std.ArrayList(Diagnostic) = .empty;
    errdefer {
        for (diagnostics.items) |d| allocator.free(d.message);
        diagnostics.deinit(allocator);
    }

    var exclusions: std.ArrayList(Exclusion) = .empty;
    errdefer exclusions.deinit(allocator);

    // A failed parse yields diagnostics and nothing else: recovered syntax
    // trees would invent declarations that do not exist in the source.
    if (ast.errors.len != 0) {
        for (ast.errors) |parse_error| {
            const loc = ast.tokenLocation(0, parse_error.token);
            const message = try std.fmt.allocPrint(
                allocator,
                "parse error: {s} near '{s}' at line {d}, column {d}",
                .{ @tagName(parse_error.tag), ast.tokenSlice(parse_error.token), loc.line + 1, loc.column + 1 },
            );
            diagnostics.append(allocator, .{
                .message = message,
                .line = loc.line + 1,
                .column = loc.column + 1,
            }) catch |err| {
                allocator.free(message);
                return err;
            };
        }
        const result = ScanResult{
            .allocator = allocator,
            .decls = &.{},
            .diagnostics = try diagnostics.toOwnedSlice(allocator),
            .exclusions = try exclusions.toOwnedSlice(allocator),
            .errors = ast.errors.len,
            .source = source_buf,
        };
        ast_freed = true;
        ast.deinit(allocator);
        return result;
    }

    var decls: std.ArrayList(Decl) = .empty;
    errdefer {
        freeDeclTree(allocator, decls.items);
        decls.deinit(allocator);
    }
    try scanDecls(allocator, &ast, ast.rootDecls(), "", null, null, &decls, &diagnostics, &exclusions);

    const owned_decls = try decls.toOwnedSlice(allocator);
    const owned_diagnostics = try diagnostics.toOwnedSlice(allocator);
    const owned_exclusions = try exclusions.toOwnedSlice(allocator);
    ast_freed = true;
    ast.deinit(allocator);
    return .{
        .allocator = allocator,
        .decls = owned_decls,
        .diagnostics = owned_diagnostics,
        .exclusions = owned_exclusions,
        .errors = 0,
        .source = source_buf,
    };
}

/// The visibility keywords that may precede a declaration's main token.
/// `simple_var_decl` nodes carry no structured visibility fields, so all var
/// decls scan backwards from their `const`/`var` token instead.
fn isVisibilityKeyword(tag: std.zig.Token.Tag) bool {
    return switch (tag) {
        .keyword_pub, .keyword_export, .keyword_extern, .keyword_threadlocal, .keyword_comptime => true,
        else => false,
    };
}

/// The earliest token of a declaration's visibility keyword run, and
/// whether that run included `pub`.
const Visibility = struct { first: std.zig.Ast.TokenIndex, public: bool };

/// Scans backwards from `token` over visibility keywords. Returns the
/// earliest keyword token (or `token` itself) and whether `pub` was seen.
fn scanVisibility(ast: *const std.zig.Ast, token: std.zig.Ast.TokenIndex) Visibility {
    var public = false;
    var i = token;
    while (i > 0 and isVisibilityKeyword(ast.tokenTag(i - 1))) {
        i -= 1;
        if (ast.tokenTag(i) == .keyword_pub) public = true;
    }
    return .{ .first = i, .public = public };
}

/// Collects the contiguous `///` doc comment tokens immediately before
/// `first`, strips their markers and surrounding whitespace, and joins the
/// lines with newlines. Returns an empty slice (unowned) when there are no
/// doc comments; `//!` container doc comments never attach to a
/// declaration.
fn collectDocs(allocator: std.mem.Allocator, ast: *const std.zig.Ast, first: std.zig.Ast.TokenIndex) ![]const u8 {
    var start = first;
    while (start > 0) {
        // Only `///` doc comments attach to a declaration; `//!` documents
        // the enclosing container or file and must not be absorbed here.
        if (ast.tokenTag(start - 1) != .doc_comment) break;
        start -= 1;
    }
    if (start == first) return "";

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);
    for (start..first) |t| {
        if (buf.items.len != 0) try buf.append(allocator, '\n');
        const text = ast.tokenSlice(@intCast(t));
        // Every collected token starts with `///`.
        const body = std.mem.trim(u8, text[3..], " \t");
        try buf.appendSlice(allocator, body);
    }
    return buf.toOwnedSlice(allocator);
}

/// Exact source span of `node`, from its first token through the last token.
fn nodeSpan(ast: *const std.zig.Ast, node: std.zig.Ast.Node.Index) []const u8 {
    const first = ast.firstToken(node);
    const last = ast.lastToken(node);
    const start = ast.tokenStart(first);
    const end = ast.tokenStart(last) + ast.tokenSlice(last).len;
    return ast.source[start..end];
}

/// Exact source span of the token range `[start, end)`, trimmed of trailing
/// whitespace.
fn tokenSpan(ast: *const std.zig.Ast, start: std.zig.Ast.TokenIndex, end: std.zig.Ast.TokenIndex) []const u8 {
    const from = ast.tokenStart(start);
    const to = ast.tokenStart(end) + ast.tokenSlice(end).len;
    return std.mem.trimEnd(u8, ast.source[from..to], " \t\r\n");
}

fn lineOf(ast: *const std.zig.Ast, token: std.zig.Ast.TokenIndex) usize {
    // `tokenLocation` is 0-based; declarations report 1-based lines.
    return ast.tokenLocation(0, token).line + 1;
}

fn joinPath(allocator: std.mem.Allocator, container_path: []const u8, name: []const u8) ![]const u8 {
    // Every non-root path is owned, so `deinit` can free any non-empty
    // `container_path`; root declarations keep the borrowed empty slice.
    if (container_path.len == 0) return try allocator.dupe(u8, name);
    return std.fmt.allocPrint(allocator, "{s}.{s}", .{ container_path, name });
}

/// The kind of a container declaration, decided by its layout keyword.
fn containerKind(ast: *const std.zig.Ast, cd: std.zig.Ast.full.ContainerDecl) ?DeclKind {
    return switch (ast.tokenTag(cd.ast.main_token)) {
        .keyword_struct => .struct_,
        .keyword_enum => .enum_,
        .keyword_union => .union_,
        .keyword_opaque => .@"opaque",
        else => null,
    };
}

/// Scans a list of sibling declarations (file root or container members).
/// `container_path` is the (borrowed) dotted path of the enclosing
/// container; `decl_name` is the enclosing declaration's name, null at the
/// file root. Each emitted declaration owns its own `container_path`, so
/// siblings never share one allocation; a declaration that is skipped —
/// with a diagnostic or a documented exclusion — gives its path allocation
/// back. `container_kind` is non-null for members of a container; enum
/// members are `enum_tag`s, struct and union members are `field`s. Skipped
/// declaration positions are recorded in `exclusions` or `diagnostics`.
fn scanDecls(
    allocator: std.mem.Allocator,
    ast: *const std.zig.Ast,
    nodes: []const std.zig.Ast.Node.Index,
    container_path: []const u8,
    decl_name: ?[]const u8,
    container_kind: ?DeclKind,
    out: *std.ArrayList(Decl),
    diagnostics: *std.ArrayList(Diagnostic),
    exclusions: *std.ArrayList(Exclusion),
) std.mem.Allocator.Error!void {
    for (nodes) |node| {
        // The path is owned here and handed to exactly one scanner; if that
        // scanner emits no declaration — or fails — the allocation comes back.
        var path_owned: ?[]const u8 = null;
        if (decl_name) |name| path_owned = try joinPath(allocator, container_path, name);
        const path = path_owned orelse container_path;
        const consumed = scanOneDecl(
            allocator,
            ast,
            node,
            path,
            container_kind,
            out,
            diagnostics,
            exclusions,
        ) catch |err| {
            if (path_owned) |owned| allocator.free(owned);
            return err;
        };
        if (!consumed) {
            if (path_owned) |owned| allocator.free(owned);
        }
    }
}

/// Dispatches one declaration node to its scanner. Returns true when a
/// declaration was emitted, meaning the emitted `Decl` owns `path`.
fn scanOneDecl(
    allocator: std.mem.Allocator,
    ast: *const std.zig.Ast,
    node: std.zig.Ast.Node.Index,
    path: []const u8,
    container_kind: ?DeclKind,
    out: *std.ArrayList(Decl),
    diagnostics: *std.ArrayList(Diagnostic),
    exclusions: *std.ArrayList(Exclusion),
) std.mem.Allocator.Error!bool {
    switch (ast.nodeTag(node)) {
        .fn_decl => {
            const proto = ast.nodeData(node).node_and_node[0];
            return try scanFunction(allocator, ast, proto, path, out, diagnostics);
        },
        .fn_proto, .fn_proto_multi, .fn_proto_one, .fn_proto_simple => {
            // `extern`/`export` declarations without a body are bare
            // prototypes at declaration position.
            return try scanFunction(allocator, ast, node, path, out, diagnostics);
        },
        // A root `var x: T align(A) = ...` parses as `local_var_decl`
        // despite being a file-scope declaration.
        .simple_var_decl, .global_var_decl, .aligned_var_decl, .local_var_decl => {
            return try scanVarDecl(allocator, ast, node, path, out, diagnostics, exclusions);
        },
        // A `comptime { ... }` block executes at compile time; it is a
        // documented non-declaration, so it becomes an exclusion.
        .@"comptime" => {
            const first = ast.firstToken(node);
            try exclusions.append(allocator, exclusionAt(ast, first, .comptime_block));
            return false;
        },
        .test_decl => {
            return try scanTestDecl(allocator, ast, node, path, out);
        },
        .container_field, .container_field_init, .container_field_align => {
            return try scanContainerMember(allocator, ast, node, path, container_kind, out, diagnostics, exclusions);
        },
        else => {
            const first = ast.firstToken(node);
            const message = try std.fmt.allocPrint(
                allocator,
                "unsupported declaration tag '{s}' at line {d}",
                .{ @tagName(ast.nodeTag(node)), lineOf(ast, first) },
            );
            diagnostics.append(allocator, .{
                .message = message,
                .line = lineOf(ast, first),
                .column = ast.tokenLocation(0, first).column + 1,
            }) catch |err| {
                allocator.free(message);
                return err;
            };
            return false;
        },
    }
}

/// An exclusion record anchored at `token`.
fn exclusionAt(ast: *const std.zig.Ast, token: std.zig.Ast.TokenIndex, reason: ExclusionReason) Exclusion {
    const loc = ast.tokenLocation(0, token);
    return .{ .reason = reason, .line = loc.line + 1, .column = loc.column + 1 };
}

fn scanFunction(
    allocator: std.mem.Allocator,
    ast: *const std.zig.Ast,
    proto_node: std.zig.Ast.Node.Index,
    container_path: []const u8,
    out: *std.ArrayList(Decl),
    diagnostics: *std.ArrayList(Diagnostic),
) !bool {
    var buffer: [1]std.zig.Ast.Node.Index = undefined;
    const proto = ast.fullFnProto(&buffer, proto_node) orelse {
        try unsupported(allocator, diagnostics, ast, ast.firstToken(proto_node), "function prototype");
        return false;
    };

    const name_token = proto.name_token orelse {
        try unsupported(allocator, diagnostics, ast, ast.firstToken(proto_node), "anonymous function");
        return false;
    };
    const first = proto.firstToken();
    const docs = try collectDocs(allocator, ast, first);
    out.append(allocator, .{
        .name = ast.tokenSlice(name_token),
        .kind = .function,
        .container_path = container_path,
        // The prototype node stops before the body block.
        .signature_text = nodeSpan(ast, proto_node),
        .docs = docs,
        .line = lineOf(ast, first),
        .public = proto.visib_token != null,
        .children = &.{},
    }) catch |err| {
        if (docs.len != 0) allocator.free(docs);
        return err;
    };
    return true;
}

fn scanVarDecl(
    allocator: std.mem.Allocator,
    ast: *const std.zig.Ast,
    node: std.zig.Ast.Node.Index,
    container_path: []const u8,
    out: *std.ArrayList(Decl),
    diagnostics: *std.ArrayList(Diagnostic),
    exclusions: *std.ArrayList(Exclusion),
) std.mem.Allocator.Error!bool {
    const mut_token = ast.nodeMainToken(node);
    const vis = scanVisibility(ast, mut_token);

    const name_token: std.zig.Ast.TokenIndex = mut_token + 1;
    if (ast.tokenTag(name_token) != .identifier) {
        try unsupported(allocator, diagnostics, ast, mut_token, "declaration without a plain identifier name");
        return false;
    }
    const name = ast.tokenSlice(name_token);
    const base_kind: DeclKind = switch (ast.tokenTag(mut_token)) {
        .keyword_const => .constant,
        .keyword_var => .variable,
        else => {
            try unsupported(allocator, diagnostics, ast, mut_token, "variable declaration keyword");
            return false;
        },
    };

    const init_node = switch (ast.nodeTag(node)) {
        .global_var_decl => ast.globalVarDecl(node).ast.init_node.unwrap(),
        .simple_var_decl => ast.nodeData(node).opt_node_and_opt_node[1].unwrap(),
        .local_var_decl => ast.nodeData(node).extra_and_opt_node[1].unwrap(),
        else => ast.nodeData(node).node_and_opt_node[1].unwrap(), // aligned_var_decl
    };

    // A const/var whose initializer is a container describes that container.
    if (init_node) |init| {
        var cbuf: [2]std.zig.Ast.Node.Index = undefined;
        if (ast.fullContainerDecl(&cbuf, init)) |cd| {
            const kind = containerKind(ast, cd) orelse {
                try unsupported(allocator, diagnostics, ast, ast.firstToken(init), "container layout");
                return false;
            };
            var members: std.ArrayList(Decl) = .empty;
            errdefer {
                freeDeclTree(allocator, members.items);
                members.deinit(allocator);
            }
            try scanDecls(allocator, ast, cd.ast.members, container_path, name, kind, &members, diagnostics, exclusions);
            const docs = try collectDocs(allocator, ast, vis.first);
            const children = members.toOwnedSlice(allocator) catch |err| {
                if (docs.len != 0) allocator.free(docs);
                return err;
            };
            // `members` is consumed; its errdefer only sees an empty list.
            out.append(allocator, .{
                .name = name,
                .kind = kind,
                .container_path = container_path,
                // Everything up to the body brace is the signature.
                .signature_text = headerBeforeBrace(ast, node, vis.first, cd.ast.main_token),
                .docs = docs,
                .line = lineOf(ast, vis.first),
                .public = vis.public,
                .children = children,
            }) catch |err| {
                if (docs.len != 0) allocator.free(docs);
                freeDeclTree(allocator, children);
                allocator.free(children);
                return err;
            };
            return true;
        }
        if (ast.nodeTag(init) == .error_set_decl) {
            try scanErrorSetDecl(allocator, ast, init, name, container_path, vis, out, diagnostics);
            return true;
        }
    }

    const docs = try collectDocs(allocator, ast, vis.first);
    out.append(allocator, .{
        .name = name,
        .kind = base_kind,
        .container_path = container_path,
        .signature_text = nodeSpan(ast, node),
        .docs = docs,
        .line = lineOf(ast, vis.first),
        .public = vis.public,
        .children = &.{},
    }) catch |err| {
        if (docs.len != 0) allocator.free(docs);
        return err;
    };
    return true;
}

/// Records a declaration the scanner cannot represent and keeps going.
fn unsupported(
    allocator: std.mem.Allocator,
    diagnostics: *std.ArrayList(Diagnostic),
    ast: *const std.zig.Ast,
    token: std.zig.Ast.TokenIndex,
    reason: []const u8,
) !void {
    const line = lineOf(ast, token);
    const message = try std.fmt.allocPrint(
        allocator,
        "unsupported declaration near '{s}' at line {d}: {s}",
        .{ ast.tokenSlice(token), line, reason },
    );
    diagnostics.append(allocator, .{
        .message = message,
        .line = line,
        .column = ast.tokenLocation(0, token).column + 1,
    }) catch |err| {
        allocator.free(message);
        return err;
    };
}

/// Exact source of the declaration from its first token up to (excluding)
/// the first `{` at or after the container layout keyword, trimmed.
fn headerBeforeBrace(
    ast: *const std.zig.Ast,
    node: std.zig.Ast.Node.Index,
    first: std.zig.Ast.TokenIndex,
    main_token: std.zig.Ast.TokenIndex,
) []const u8 {
    var t = main_token;
    while (ast.tokenTag(t) != .l_brace and ast.tokenTag(t) != .eof) t += 1;
    if (ast.tokenTag(t) == .eof) return nodeSpan(ast, node);
    const from = ast.tokenStart(first);
    const to = ast.tokenStart(t);
    return std.mem.trimEnd(u8, ast.source[from..to], " \t\r\n");
}

/// `const Name = error { A, B };` — the members are plain tokens between
/// the braces, so they are scanned as tokens, not AST nodes.
fn scanErrorSetDecl(
    allocator: std.mem.Allocator,
    ast: *const std.zig.Ast,
    init: std.zig.Ast.Node.Index,
    name: []const u8,
    container_path: []const u8,
    vis: Visibility,
    out: *std.ArrayList(Decl),
    diagnostics: *std.ArrayList(Diagnostic),
) !void {
    const braces = ast.nodeData(init).token_and_token;
    const lbrace = braces[0];
    const rbrace = braces[1];

    var members: std.ArrayList(Decl) = .empty;
    errdefer {
        freeDeclTree(allocator, members.items);
        members.deinit(allocator);
    }
    var t: std.zig.Ast.TokenIndex = lbrace + 1;
    while (t < rbrace) : (t += 1) {
        switch (ast.tokenTag(t)) {
            .comma, .doc_comment, .container_doc_comment => {},
            .identifier => {
                // A `///` doc comment directly above a member belongs to it.
                const docs = try collectDocs(allocator, ast, t);
                const member_path = joinPath(allocator, container_path, name) catch |err| {
                    if (docs.len != 0) allocator.free(docs);
                    return err;
                };
                const member: Decl = .{
                    .name = ast.tokenSlice(t),
                    .kind = .error_member,
                    .container_path = member_path,
                    .signature_text = ast.tokenSlice(t),
                    .docs = docs,
                    .line = lineOf(ast, t),
                    .public = false,
                    .children = &.{},
                };
                members.append(allocator, member) catch |err| {
                    if (docs.len != 0) allocator.free(docs);
                    allocator.free(member_path);
                    return err;
                };
            },
            else => try unsupported(allocator, diagnostics, ast, t, "error set member"),
        }
    }

    const docs = try collectDocs(allocator, ast, vis.first);
    // A failed `toOwnedSlice` leaves `members` intact for its errdefer; the
    // docs still need releasing by hand.
    const children = members.toOwnedSlice(allocator) catch |err| {
        if (docs.len != 0) allocator.free(docs);
        return err;
    };
    out.append(allocator, .{
        .name = name,
        .kind = .error_set,
        .container_path = container_path,
        .signature_text = tokenSpan(ast, vis.first, lbrace),
        .docs = docs,
        .line = lineOf(ast, vis.first),
        .public = vis.public,
        .children = children,
    }) catch |err| {
        if (docs.len != 0) allocator.free(docs);
        freeDeclTree(allocator, children);
        allocator.free(children);
        return err;
    };
}

/// `test "name" {}`, `test identifier {}`, or bare `test {}`.
fn scanTestDecl(
    allocator: std.mem.Allocator,
    ast: *const std.zig.Ast,
    node: std.zig.Ast.Node.Index,
    container_path: []const u8,
    out: *std.ArrayList(Decl),
) !bool {
    const test_token = ast.nodeMainToken(node);
    const name_token = ast.nodeData(node).opt_token_and_node[0].unwrap();
    // Without a name token the `test` keyword itself names the declaration.
    const last = name_token orelse test_token;
    const docs = try collectDocs(allocator, ast, test_token);
    out.append(allocator, .{
        .name = ast.tokenSlice(last),
        .kind = .@"test",
        .container_path = container_path,
        .signature_text = tokenSpan(ast, test_token, last),
        .docs = docs,
        .line = lineOf(ast, test_token),
        .public = false,
        .children = &.{},
    }) catch |err| {
        if (docs.len != 0) allocator.free(docs);
        return err;
    };
    return true;
}

/// A struct or union member with `name: type [= value]`. Enum members share
/// these node shapes but are classified as `enum_tag` via `container_kind`.
fn scanContainerMember(
    allocator: std.mem.Allocator,
    ast: *const std.zig.Ast,
    node: std.zig.Ast.Node.Index,
    container_path: []const u8,
    container_kind: ?DeclKind,
    out: *std.ArrayList(Decl),
    diagnostics: *std.ArrayList(Diagnostic),
    exclusions: *std.ArrayList(Exclusion),
) !bool {
    const cf = ast.fullContainerField(node) orelse {
        try unsupported(allocator, diagnostics, ast, ast.firstToken(node), "container field");
        return false;
    };
    const name_token = cf.ast.main_token;
    // In a struct a tuple-like field (`struct { u32, u8 }`) is a bare type
    // with no name to key on; it is an element of the tuple type, not a
    // declaration, so it is skipped without a diagnostic. In enums the bare
    // identifier *is* the tag name, and in unions a bare member is a valid
    // payload-less tag.
    if (container_kind == .struct_ and cf.ast.tuple_like) {
        try exclusions.append(allocator, exclusionAt(ast, name_token, .tuple_element));
        return false;
    }
    if (ast.tokenTag(name_token) != .identifier) {
        try unsupported(allocator, diagnostics, ast, name_token, "container member without a plain identifier name");
        return false;
    }
    const first = cf.firstToken();
    const docs = try collectDocs(allocator, ast, first);
    out.append(allocator, .{
        .name = ast.tokenSlice(name_token),
        .kind = if (container_kind == .enum_) .enum_tag else .field,
        .container_path = container_path,
        .signature_text = nodeSpan(ast, node),
        .docs = docs,
        .line = lineOf(ast, first),
        .public = false,
        .children = &.{},
    }) catch |err| {
        if (docs.len != 0) allocator.free(docs);
        return err;
    };
    return true;
}

// Tests below. The three brief tests come first, verbatim; the rest pin the
// classification rules the corpus census depends on.
const testing = std.testing;

test "extracts visibility, name, and exact signature" {
    const src = "/// Adds.\npub fn add(a: i32, b: i32) i32 { return a + b; }";
    var r = try scanSource(testing.allocator, src, "add.zig");
    defer r.deinit();
    try testing.expectEqualStrings("pub fn add(a: i32, b: i32) i32", r.decls[0].signature_text);
    try testing.expectEqualStrings("Adds.", r.decls[0].docs);
    try testing.expect(r.decls[0].public);
    try testing.expectEqual(DeclKind.function, r.decls[0].kind);
    try testing.expectEqualStrings("add", r.decls[0].name);
    try testing.expectEqualStrings("", r.decls[0].container_path);
    try testing.expectEqual(@as(usize, 0), r.errors);
    try testing.expectEqual(@as(usize, 0), r.diagnostics.len);
}

test "nested container members and fields" {
    const src =
        \\pub const Foo = struct {
        \\    x: u32,
        \\    pub fn get(self: Foo) u32 { return self.x; }
        \\};
    ;
    var r = try scanSource(testing.allocator, src, "foo.zig");
    defer r.deinit();
    try testing.expectEqualStrings("Foo", r.find("get").?.container_path);
    try testing.expectEqualStrings("x", r.decls[0].children[0].name);
    try testing.expectEqual(DeclKind.struct_, r.decls[0].kind);
    try testing.expect(r.decls[0].public);
    try testing.expectEqual(DeclKind.field, r.decls[0].children[0].kind);
    try testing.expectEqualStrings("Foo", r.decls[0].children[0].container_path);
    try testing.expectEqualStrings("x: u32", r.decls[0].children[0].signature_text);
    try testing.expect(!r.decls[0].children[0].public);
    try testing.expectEqual(DeclKind.function, r.find("get").?.kind);
    try testing.expect(r.find("get").?.public);
    try testing.expectEqualStrings("pub fn get(self: Foo) u32", r.find("get").?.signature_text);
}

test "parse errors are reported not recovered into nodes" {
    const src = "pub fn broken( {";
    var r = try scanSource(testing.allocator, src, "bad.zig");
    defer r.deinit();
    try testing.expect(r.errors > 0);
    try testing.expectEqual(@as(usize, 0), r.decls.len);
    try testing.expect(r.diagnostics.len > 0);
}

test "classifies constants, variables, and tests" {
    const src =
        \\pub const answer = 42;
        \\var counter: u32 = 0;
        \\test "counts" {}
    ;
    var r = try scanSource(testing.allocator, src, "mix.zig");
    defer r.deinit();
    try testing.expectEqual(@as(usize, 3), r.decls.len);
    try testing.expectEqual(DeclKind.constant, r.decls[0].kind);
    try testing.expect(r.decls[0].public);
    try testing.expectEqualStrings("answer", r.decls[0].name);
    try testing.expectEqualStrings("pub const answer = 42", r.decls[0].signature_text);
    try testing.expectEqual(DeclKind.variable, r.decls[1].kind);
    try testing.expect(!r.decls[1].public);
    try testing.expectEqualStrings("var counter: u32 = 0", r.decls[1].signature_text);
    try testing.expectEqual(DeclKind.@"test", r.decls[2].kind);
    try testing.expectEqualStrings("\"counts\"", r.decls[2].name);
    try testing.expectEqualStrings("test \"counts\"", r.decls[2].signature_text);
}

test "classifies enum, union, opaque, and error set containers" {
    const src =
        \\pub const E = enum { Red, Green = 2 };
        \\pub const U = union(enum) { a: i32, b: u8 };
        \\const O = opaque {};
        \\pub const Err = error { Bad, Worse };
    ;
    var r = try scanSource(testing.allocator, src, "kinds.zig");
    defer r.deinit();
    try testing.expectEqual(@as(usize, 4), r.decls.len);

    try testing.expectEqual(DeclKind.enum_, r.decls[0].kind);
    try testing.expectEqualStrings("pub const E = enum", r.decls[0].signature_text);
    try testing.expectEqual(@as(usize, 2), r.decls[0].children.len);
    try testing.expectEqual(DeclKind.enum_tag, r.decls[0].children[0].kind);
    try testing.expectEqualStrings("Red", r.decls[0].children[0].name);
    try testing.expectEqualStrings("E", r.decls[0].children[0].container_path);
    try testing.expectEqualStrings("Green = 2", r.decls[0].children[1].signature_text);

    try testing.expectEqual(DeclKind.union_, r.decls[1].kind);
    try testing.expectEqualStrings("pub const U = union(enum)", r.decls[1].signature_text);
    try testing.expectEqual(DeclKind.field, r.decls[1].children[0].kind);
    try testing.expectEqualStrings("a: i32", r.decls[1].children[0].signature_text);

    try testing.expectEqual(DeclKind.@"opaque", r.decls[2].kind);
    try testing.expect(!r.decls[2].public);
    try testing.expectEqualStrings("const O = opaque", r.decls[2].signature_text);

    try testing.expectEqual(DeclKind.error_set, r.decls[3].kind);
    try testing.expectEqual(@as(usize, 2), r.decls[3].children.len);
    try testing.expectEqual(DeclKind.error_member, r.decls[3].children[0].kind);
    try testing.expectEqualStrings("Bad", r.decls[3].children[0].name);
    try testing.expectEqualStrings("Err", r.decls[3].children[0].container_path);
}

test "multi-line doc comments are stripped and joined" {
    const src =
        \\/// First line.
        \\/// Second line.
        \\pub fn f() void {}
        \\fn g() void {}
    ;
    var r = try scanSource(testing.allocator, src, "docs.zig");
    defer r.deinit();
    try testing.expectEqualStrings("First line.\nSecond line.", r.decls[0].docs);
    try testing.expectEqualStrings("", r.decls[1].docs);
}

test "member doc comments attach to the member" {
    const src =
        \\pub const S = struct {
        \\    //! file-level, not a member doc
        \\    /// Adds one.
        \\    pub fn bump(self: *u32) void { self.* += 1; }
        \\};
    ;
    var r = try scanSource(testing.allocator, src, "memberdocs.zig");
    defer r.deinit();
    const bump = r.find("bump").?;
    try testing.expectEqualStrings("Adds one.", bump.docs);
}

test "extern function without body keeps its prototype signature" {
    const src = "pub extern \"c\" fn cfunc() void;";
    var r = try scanSource(testing.allocator, src, "ext.zig");
    defer r.deinit();
    try testing.expectEqual(@as(usize, 1), r.decls.len);
    try testing.expectEqual(DeclKind.function, r.decls[0].kind);
    try testing.expectEqualStrings("cfunc", r.decls[0].name);
    try testing.expect(r.decls[0].public);
    try testing.expectEqualStrings("pub extern \"c\" fn cfunc() void", r.decls[0].signature_text);
}

test "root export functions are captured without pub" {
    const src =
        \\export fn exported() void {}
        \\export fn ext2() void;
    ;
    var r = try scanSource(testing.allocator, src, "export.zig");
    defer r.deinit();
    try testing.expectEqual(@as(usize, 2), r.decls.len);
    try testing.expectEqual(DeclKind.function, r.decls[0].kind);
    try testing.expectEqualStrings("exported", r.decls[0].name);
    // `export` is not `pub`: the declaration stays private.
    try testing.expect(!r.decls[0].public);
    try testing.expectEqualStrings("export fn exported() void", r.decls[0].signature_text);
    // Without a body the declaration is a bare prototype node.
    try testing.expectEqualStrings("export fn ext2() void", r.decls[1].signature_text);
    try testing.expectEqual(@as(usize, 0), r.diagnostics.len);
}

test "extern blocks are parse errors in 0.17.1, not declarations" {
    // `extern "c" { ... }` does not parse in the 0.17.1 grammar; the file
    // must yield diagnostics and zero declarations, never invented nodes.
    const src =
        \\extern "c" {
        \\    fn f() void;
        \\}
    ;
    var r = try scanSource(testing.allocator, src, "externblock.zig");
    defer r.deinit();
    try testing.expect(r.errors > 0);
    try testing.expectEqual(@as(usize, 0), r.decls.len);
    try testing.expect(r.diagnostics.len > 0);
}

test "error set members carry their doc comments" {
    const src =
        \\pub const Err = error {
        \\    /// Bad thing.
        \\    Bad,
        \\    Worse,
        \\};
    ;
    var r = try scanSource(testing.allocator, src, "errdocs.zig");
    defer r.deinit();
    try testing.expectEqual(@as(usize, 2), r.decls[0].children.len);
    try testing.expectEqualStrings("Bad thing.", r.decls[0].children[0].docs);
    try testing.expectEqualStrings("", r.decls[0].children[1].docs);
}

test "line numbers are 1-based and point at the first token" {
    const src =
        \\const a = 1;
        \\
        \\
        \\/// Two below.
        \\pub const b = 2;
    ;
    var r = try scanSource(testing.allocator, src, "lines.zig");
    defer r.deinit();
    try testing.expectEqual(@as(usize, 1), r.decls[0].line);
    try testing.expectEqual(@as(usize, 5), r.decls[1].line);
}

test "container_path nests through nested containers" {
    const src =
        \\pub const A = struct {
        \\    pub const B = struct {
        \\        pub fn c() void {}
        \\    };
        \\};
    ;
    var r = try scanSource(testing.allocator, src, "nest.zig");
    defer r.deinit();
    try testing.expectEqualStrings("A", r.find("B").?.container_path);
    try testing.expectEqualStrings("A.B", r.find("c").?.container_path);
    try testing.expectEqualStrings("A.B", r.find("c").?.container_path);
}

test "comptime blocks are skipped silently, not diagnosed" {
    const src =
        \\comptime {
        \\    _ = 1;
        \\}
        \\pub const ok = 1;
    ;
    var r = try scanSource(testing.allocator, src, "diag.zig");
    defer r.deinit();
    try testing.expectEqual(@as(usize, 0), r.errors);
    try testing.expectEqual(@as(usize, 0), r.diagnostics.len);
    try testing.expectEqual(@as(usize, 1), r.decls.len);
    try testing.expectEqualStrings("ok", r.decls[0].name);
    // The skip is a documented exclusion, not a diagnostic.
    try testing.expectEqual(@as(usize, 1), r.exclusions.len);
    try testing.expectEqual(ExclusionReason.comptime_block, r.exclusions[0].reason);
    try testing.expectEqual(@as(usize, 1), r.exclusions[0].line);
}

test "tuple struct elements are skipped silently, not diagnosed" {
    // `struct { u32, u8 }` elements are unnamed type entries, not
    // declarations; the container itself is still extracted.
    const src = "pub const T = struct { u32, u8 };";
    var r = try scanSource(testing.allocator, src, "tuple.zig");
    defer r.deinit();
    try testing.expectEqual(@as(usize, 0), r.errors);
    try testing.expectEqual(@as(usize, 0), r.diagnostics.len);
    try testing.expectEqual(@as(usize, 1), r.decls.len);
    try testing.expectEqualStrings("T", r.decls[0].name);
    try testing.expectEqual(@as(usize, 0), r.decls[0].children.len);
    try testing.expectEqual(@as(usize, 2), r.exclusions.len);
    try testing.expectEqual(ExclusionReason.tuple_element, r.exclusions[0].reason);
    try testing.expectEqual(ExclusionReason.tuple_element, r.exclusions[1].reason);
}

test "unsupported declarations become diagnostics, not decls" {
    // An anonymous function member parses, but it has no name to key on;
    // it must surface as a diagnostic instead of an invented declaration.
    const src = "pub const S = struct { fn() void {} };";
    var r = try scanSource(testing.allocator, src, "anon.zig");
    defer r.deinit();
    try testing.expectEqual(@as(usize, 0), r.errors);
    try testing.expectEqual(@as(usize, 1), r.diagnostics.len);
    try testing.expect(std.mem.indexOf(u8, r.diagnostics[0].message, "anonymous") != null);
    try testing.expectEqual(@as(usize, 1), r.decls.len);
    try testing.expectEqualStrings("S", r.decls[0].name);
    try testing.expectEqual(@as(usize, 0), r.decls[0].children.len);
}

test "corpus-wide: every std file parses with zero errors" {
    var c = try corpus.load("vendor/zig-0.17.1", testing.allocator);
    defer c.deinit();
    const files = try corpus.listStdTar(c.std_tar, testing.allocator);
    defer {
        corpus.freeTarFiles(testing.allocator, files);
        testing.allocator.free(files);
    }

    try testing.expectEqual(@as(u32, 538), files.len);
    for (files) |file| {
        var r = try scanSource(testing.allocator, file.data, file.path);
        defer r.deinit();
        if (r.errors != 0) {
            std.debug.print("parse errors in {s}: {d}\n", .{ file.path, r.errors });
        }
        try testing.expectEqual(@as(usize, 0), r.errors);
        if (build_options.strict_diagnostics) {
            for (r.diagnostics) |d| {
                std.debug.print("diagnostic in {s}:{d}: {s}\n", .{ file.path, d.line, d.message });
            }
            try testing.expectEqual(@as(usize, 0), r.diagnostics.len);
        }
    }
}

test "ast candidate counts match the manifest census and census.json" {
    var c = try corpus.load("vendor/zig-0.17.1", testing.allocator);
    defer c.deinit();
    const files = try corpus.listStdTar(c.std_tar, testing.allocator);
    defer {
        corpus.freeTarFiles(testing.allocator, files);
        testing.allocator.free(files);
    }
    var census = try corpus.loadCensus("vendor/zig-0.17.1", testing.allocator);
    defer census.deinit();

    // One census entry per std file, and the census is sorted by path.
    try testing.expectEqual(@as(usize, c.manifest.counts.std_files), census.files.len);
    for (1..census.files.len) |i| {
        try testing.expect(
            std.mem.order(u8, census.files[i - 1].path, census.files[i].path) == .lt,
        );
    }

    var sum = DeclCounts{};
    for (files) |file| {
        var r = try scanSource(testing.allocator, file.data, file.path);
        defer r.deinit();
        const counts = countDecls(r.decls);
        sum.add(counts);

        // The per-file census entry must match a fresh scan exactly.
        const entry = for (census.files) |f| {
            if (std.mem.eql(u8, f.path, file.path)) break f;
        } else {
            return error.MissingCensusEntry;
        };
        try testing.expectEqual(counts.total, entry.candidates);
        try testing.expectEqual(counts.roots, entry.roots);
        try testing.expectEqual(counts.kindCount(.function), censusKindCount(entry, .function));
        try testing.expectEqual(counts.kindCount(.constant), censusKindCount(entry, .constant));
        try testing.expectEqual(counts.kindCount(.@"test"), censusKindCount(entry, .@"test"));
        try testing.expectEqual(counts.total, entry.by_kind_total());
    }

    // The manifest aggregates the same totals, with every kind named.
    try testing.expectEqual(@as(u32, sum.total), c.manifest.counts.ast_candidates);
    try testing.expectEqual(@as(u32, sum.roots), c.manifest.counts.ast_roots);
    for (c.manifest.counts.ast_by_kind) |kc| {
        const kind = std.meta.stringToEnum(DeclKind, kc.kind) orelse return error.UnknownCensusKind;
        try testing.expectEqual(@as(u32, sum.kindCount(kind)), kc.count);
    }
}

/// The census count for one `DeclKind` in a `census.json` entry; kinds with
/// no occurrences are absent from `by_kind` and count as zero.
fn censusKindCount(entry: corpus.CensusFile, kind: DeclKind) u32 {
    for (entry.by_kind) |kc| {
        if (std.mem.eql(u8, kc.kind, @tagName(kind))) return kc.count;
    }
    return 0;
}
