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
pub const Diagnostic = struct {
    message: []const u8,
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
    /// Number of `std.zig.Ast` parse errors; nonzero means `decls` is empty.
    errors: usize,
    source: [:0]const u8,

    pub fn deinit(self: *ScanResult) void {
        freeDeclTree(self.allocator, self.decls);
        self.allocator.free(self.decls);
        for (self.diagnostics) |d| self.allocator.free(d.message);
        self.allocator.free(self.diagnostics);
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
            try diagnostics.append(allocator, .{
                .message = message,
                .line = loc.line + 1,
                .column = loc.column + 1,
            });
        }
        const result = ScanResult{
            .allocator = allocator,
            .decls = &.{},
            .diagnostics = try diagnostics.toOwnedSlice(allocator),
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
    try scanDecls(allocator, &ast, ast.rootDecls(), "", null, null, &decls, &diagnostics);

    const owned_decls = try decls.toOwnedSlice(allocator);
    const owned_diagnostics = try diagnostics.toOwnedSlice(allocator);
    ast_freed = true;
    ast.deinit(allocator);
    return .{
        .allocator = allocator,
        .decls = owned_decls,
        .diagnostics = owned_diagnostics,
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
/// siblings never share one allocation; a declaration that is skipped
/// (diagnostic instead) gives its path allocation back. `container_kind` is
/// non-null for members of a container; enum members are `enum_tag`s, struct
/// and union members are `field`s.
fn scanDecls(
    allocator: std.mem.Allocator,
    ast: *const std.zig.Ast,
    nodes: []const std.zig.Ast.Node.Index,
    container_path: []const u8,
    decl_name: ?[]const u8,
    container_kind: ?DeclKind,
    out: *std.ArrayList(Decl),
    diagnostics: *std.ArrayList(Diagnostic),
) std.mem.Allocator.Error!void {
    for (nodes) |node| {
        // The path is owned here and handed to exactly one scanner; if that
        // scanner emits no declaration, the allocation comes back.
        var path_owned: ?[]const u8 = null;
        if (decl_name) |name| path_owned = try joinPath(allocator, container_path, name);
        const path = path_owned orelse container_path;
        var consumed = false;
        switch (ast.nodeTag(node)) {
            .fn_decl => {
                const proto = ast.nodeData(node).node_and_node[0];
                consumed = try scanFunction(allocator, ast, proto, path, out, diagnostics);
            },
            .fn_proto, .fn_proto_multi, .fn_proto_one, .fn_proto_simple => {
                // `extern`/`export` declarations without a body are bare
                // prototypes at declaration position.
                consumed = try scanFunction(allocator, ast, node, path, out, diagnostics);
            },
            // A root `var x: T align(A) = ...` parses as `local_var_decl`
            // despite being a file-scope declaration.
            .simple_var_decl, .global_var_decl, .aligned_var_decl, .local_var_decl => {
                consumed = try scanVarDecl(allocator, ast, node, path, out, diagnostics);
            },
            // A `comptime { ... }` block executes at compile time; it is a
            // known non-declaration, so it is skipped without a diagnostic.
            .@"comptime" => {},
            .test_decl => {
                consumed = try scanTestDecl(allocator, ast, node, path, out);
            },
            .container_field, .container_field_init, .container_field_align => {
                consumed = try scanContainerMember(allocator, ast, node, path, container_kind, out, diagnostics);
            },
            else => {
                try diagnostics.append(allocator, .{
                    .message = try std.fmt.allocPrint(
                        allocator,
                        "unsupported declaration tag '{s}' at line {d}",
                        .{ @tagName(ast.nodeTag(node)), lineOf(ast, ast.firstToken(node)) },
                    ),
                    .line = lineOf(ast, ast.firstToken(node)),
                    .column = 1,
                });
            },
        }
        if (!consumed) {
            if (path_owned) |owned| allocator.free(owned);
        }
    }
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
    try out.append(allocator, .{
        .name = ast.tokenSlice(name_token),
        .kind = .function,
        .container_path = container_path,
        // The prototype node stops before the body block.
        .signature_text = nodeSpan(ast, proto_node),
        .docs = try collectDocs(allocator, ast, first),
        .line = lineOf(ast, first),
        .public = proto.visib_token != null,
        .children = &.{},
    });
    return true;
}

fn scanVarDecl(
    allocator: std.mem.Allocator,
    ast: *const std.zig.Ast,
    node: std.zig.Ast.Node.Index,
    container_path: []const u8,
    out: *std.ArrayList(Decl),
    diagnostics: *std.ArrayList(Diagnostic),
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
            try scanDecls(allocator, ast, cd.ast.members, container_path, name, kind, &members, diagnostics);
            try out.append(allocator, .{
                .name = name,
                .kind = kind,
                .container_path = container_path,
                // Everything up to the body brace is the signature.
                .signature_text = headerBeforeBrace(ast, node, vis.first, cd.ast.main_token),
                .docs = try collectDocs(allocator, ast, vis.first),
                .line = lineOf(ast, vis.first),
                .public = vis.public,
                .children = try members.toOwnedSlice(allocator),
            });
            return true;
        }
        if (ast.nodeTag(init) == .error_set_decl) {
            try scanErrorSetDecl(allocator, ast, init, name, container_path, vis, out, diagnostics);
            return true;
        }
    }

    try out.append(allocator, .{
        .name = name,
        .kind = base_kind,
        .container_path = container_path,
        .signature_text = nodeSpan(ast, node),
        .docs = try collectDocs(allocator, ast, vis.first),
        .line = lineOf(ast, vis.first),
        .public = vis.public,
        .children = &.{},
    });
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
    try diagnostics.append(allocator, .{
        .message = try std.fmt.allocPrint(
            allocator,
            "unsupported declaration near '{s}' at line {d}: {s}",
            .{ ast.tokenSlice(token), line, reason },
        ),
        .line = line,
        .column = ast.tokenLocation(0, token).column + 1,
    });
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
            .identifier => try members.append(allocator, .{
                .name = ast.tokenSlice(t),
                .kind = .error_member,
                .container_path = try joinPath(allocator, container_path, name),
                .signature_text = ast.tokenSlice(t),
                .docs = "",
                .line = lineOf(ast, t),
                .public = false,
                .children = &.{},
            }),
            else => try unsupported(allocator, diagnostics, ast, t, "error set member"),
        }
    }

    try out.append(allocator, .{
        .name = name,
        .kind = .error_set,
        .container_path = container_path,
        .signature_text = tokenSpan(ast, vis.first, lbrace),
        .docs = try collectDocs(allocator, ast, vis.first),
        .line = lineOf(ast, vis.first),
        .public = vis.public,
        .children = try members.toOwnedSlice(allocator),
    });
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
    try out.append(allocator, .{
        .name = ast.tokenSlice(last),
        .kind = .@"test",
        .container_path = container_path,
        .signature_text = tokenSpan(ast, test_token, last),
        .docs = try collectDocs(allocator, ast, test_token),
        .line = lineOf(ast, test_token),
        .public = false,
        .children = &.{},
    });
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
    if (container_kind == .struct_ and cf.ast.tuple_like) return false;
    if (ast.tokenTag(name_token) != .identifier) {
        try unsupported(allocator, diagnostics, ast, name_token, "container member without a plain identifier name");
        return false;
    }
    try out.append(allocator, .{
        .name = ast.tokenSlice(name_token),
        .kind = if (container_kind == .enum_) .enum_tag else .field,
        .container_path = container_path,
        .signature_text = nodeSpan(ast, node),
        .docs = try collectDocs(allocator, ast, cf.firstToken()),
        .line = lineOf(ast, cf.firstToken()),
        .public = false,
        .children = &.{},
    });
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

test "ast candidate count matches the manifest census" {
    var c = try corpus.load("vendor/zig-0.17.1", testing.allocator);
    defer c.deinit();
    const files = try corpus.listStdTar(c.std_tar, testing.allocator);
    defer {
        corpus.freeTarFiles(testing.allocator, files);
        testing.allocator.free(files);
    }

    var candidates: usize = 0;
    for (files) |file| {
        var r = try scanSource(testing.allocator, file.data, file.path);
        defer r.deinit();
        candidates += r.decls.len;
    }
    try testing.expectEqual(c.manifest.counts.ast_candidates, candidates);
}
