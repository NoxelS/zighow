//! Adapter from the pinned language-reference HTML to typed sections and
//! examples.
//!
//! `zhtml` parses the document non-destructively; this module maps the DOM
//! onto `Section` (heading, own prose body, child sections, owned examples)
//! and `Example` (verbatim `<pre>` text plus caption and source line).
//! Example kind classification and formal-grammar ownership are later tasks;
//! `grammar_text` stays empty here.

const std = @import("std");
const html = @import("html");
const corpus = @import("corpus.zig");
const testing = std.testing;

/// Parse mode shared by every call: caller bytes stay untouched, and every
/// text node survives, because whitespace-only nodes inside `<pre>` carry
/// meaningful code indentation.
const parse_options: html.ParseOptions = .{
    .non_destructive = true,
    .drop_whitespace_text_nodes = .none,
};

const Node = parse_options.Node();

pub const ExampleKind = enum { zig, shell, output, other };

/// One `<pre>` block from the reference. `ordinal` is its 0-based position in
/// `LanguageReference.examples`; `source_line` is the 1-based line of the
/// `<pre>` tag in the source HTML.
pub const Example = struct {
    ordinal: u32,
    code: []const u8,
    caption: []const u8,
    kind: ExampleKind,
    source_line: usize,
};

/// One heading (`h2`–`h4`) and the content it owns. `body` holds only this
/// section's own prose; child sections live in `children` and are never
/// folded into a parent body. `children` and `example_ids` index into
/// `LanguageReference.sections` / `.examples`.
pub const Section = struct {
    id: []const u8,
    title: []const u8,
    level: u8,
    body: []const u8,
    children: []u32,
    example_ids: []u32,
    source_line: usize,
};

/// A non-fatal observation about the source document.
pub const Diagnostic = struct {
    message: []const u8,
};

pub const LanguageReference = struct {
    sections: []Section,
    examples: []Example,
    /// Raw text of the PEG grammar block. Owned by the grammar-extraction
    /// task; the section adapter leaves it empty.
    grammar_text: []const u8,
    diagnostics: []Diagnostic,
    /// The allocator that owns every slice above, kept so `deinit` can free.
    allocator: std.mem.Allocator,

    /// The section with `id`, if the document has one.
    pub fn section(self: *const LanguageReference, id: []const u8) ?Section {
        for (self.sections) |s| {
            if (std.mem.eql(u8, s.id, id)) return s;
        }
        return null;
    }

    pub fn deinit(self: *LanguageReference) void {
        for (self.sections) |s| {
            self.allocator.free(s.id);
            self.allocator.free(s.title);
            self.allocator.free(s.body);
            self.allocator.free(s.children);
            self.allocator.free(s.example_ids);
        }
        self.allocator.free(self.sections);
        for (self.examples) |e| {
            self.allocator.free(e.code);
            self.allocator.free(e.caption);
        }
        self.allocator.free(self.examples);
        for (self.diagnostics) |d| self.allocator.free(d.message);
        self.allocator.free(self.diagnostics);
        // `grammar_text` is a static empty literal until the grammar task
        // owns it; there is nothing to free here.
        self.* = undefined;
    }
};

/// Structural problems that must abort extraction instead of shifting text
/// into the wrong section.
pub const Error = error{
    /// A heading without an `id` attribute cannot become a section.
    MissingHeadingId,
    /// Two headings share one `id`; section identity would be ambiguous.
    DuplicateHeadingId,
    /// A heading level jumps more than one step (for example `h2` to `h4`),
    /// so the hierarchy cannot be reconstructed faithfully.
    ImpossibleHeadingOrder,
};

/// Section under construction: owned strings plus growable child/example/body
/// buffers, flattened into `Section` once extraction succeeds.
const SectionBuilder = struct {
    id: []const u8,
    title: []const u8,
    level: u8,
    source_line: usize,
    children: std.ArrayList(u32),
    example_ids: std.ArrayList(u32),
    body: std.ArrayList(u8),

    fn free(self: *SectionBuilder, allocator: std.mem.Allocator) void {
        allocator.free(self.id);
        allocator.free(self.title);
        self.children.deinit(allocator);
        self.example_ids.deinit(allocator);
        self.body.deinit(allocator);
    }
};

/// Extracts sections, examples, and prose from language-reference HTML.
pub fn extract(allocator: std.mem.Allocator, html_bytes: []const u8) !LanguageReference {
    var doc = try parse_options.parse(allocator, html_bytes);
    defer doc.deinit();

    var lines = try LineIndex.init(allocator, html_bytes);
    defer lines.deinit(allocator);

    var sections = std.ArrayList(SectionBuilder).empty;
    errdefer {
        for (sections.items) |*sb| sb.free(allocator);
        sections.deinit(allocator);
    }

    var examples = std.ArrayList(Example).empty;
    errdefer {
        for (examples.items) |e| {
            allocator.free(e.code);
            allocator.free(e.caption);
        }
        examples.deinit(allocator);
    }

    var query = doc.query("h2,h3,h4");
    const headings = try query.collect(allocator);
    defer allocator.free(headings);

    // Pass 1: validate headings and record identity in source order.
    var prev_level: ?u8 = null;
    for (headings) |heading| {
        const level = headingLevel(heading.tagName()) orelse unreachable;
        if (prev_level) |pl| {
            if (level > pl + 1) return error.ImpossibleHeadingOrder;
        }
        prev_level = level;

        var id_result = (try heading.getAttributeValue(allocator, "id")) orelse return error.MissingHeadingId;
        defer id_result.free(allocator);
        for (sections.items) |existing| {
            if (std.mem.eql(u8, existing.id, id_result.value)) return error.DuplicateHeadingId;
        }
        const id = try allocator.dupe(u8, id_result.value);
        const title = try headingTitle(heading, allocator);

        try sections.append(allocator, .{
            .id = id,
            .title = title,
            .level = level,
            .source_line = lines.lineOf(@intCast(heading.raw().name_or_text.start)),
            .children = .empty,
            .example_ids = .empty,
            .body = .empty,
        });
    }

    // Pass 2: nest sections by heading level. The stack holds indices of
    // open ancestors; a heading closes every ancestor at its own level or
    // deeper.
    var stack = std.ArrayList(usize).empty;
    defer stack.deinit(allocator);
    for (sections.items, 0..) |*section, i| {
        while (stack.items.len > 0 and sections.items[stack.items[stack.items.len - 1]].level >= section.level) {
            _ = stack.pop();
        }
        if (stack.items.len > 0) {
            const parent = stack.items[stack.items.len - 1];
            try sections.items[parent].children.append(allocator, @intCast(i));
        }
        try stack.append(allocator, i);
    }

    // Pass 3: walk each heading's own siblings until the next heading of any
    // level. Every `<pre>` in a sibling's subtree becomes an example of this
    // section, in document order; non-example containers also contribute
    // their prose to the section body.
    for (headings, sections.items) |heading, *section| {
        var sibling = heading.nextSibling() orelse continue;
        while (true) {
            const tag = sibling.tagName();
            if (headingLevel(tag) != null) break;

            const is_example_container = std.mem.eql(u8, tag, "figure") or std.mem.eql(u8, tag, "pre");
            if (!is_example_container) {
                const text = try ownedText(sibling, .{ .normalize_whitespace = true, .unescape = true }, allocator);
                if (std.mem.trim(u8, text, " \t\r\n").len != 0) {
                    if (section.body.items.len > 0) try section.body.append(allocator, '\n');
                    try section.body.appendSlice(allocator, text);
                }
                allocator.free(text);
            }
            try collectExamples(sibling, &examples, &section.example_ids, lines, allocator);
            sibling = sibling.nextSibling() orelse break;
        }
    }

    // Flatten builders into the final owned slices.
    var out_sections = try allocator.alloc(Section, sections.items.len);
    for (sections.items, 0..) |*sb, i| {
        out_sections[i] = .{
            .id = sb.id,
            .title = sb.title,
            .level = sb.level,
            .body = try sb.body.toOwnedSlice(allocator),
            .children = try sb.children.toOwnedSlice(allocator),
            .example_ids = try sb.example_ids.toOwnedSlice(allocator),
            .source_line = sb.source_line,
        };
    }
    sections.deinit(allocator);

    return .{
        .sections = out_sections,
        .examples = try examples.toOwnedSlice(allocator),
        .grammar_text = "",
        .diagnostics = &.{},
        .allocator = allocator,
    };
}

/// Registers every `<pre>` in `root`'s subtree (including `root` itself) as
/// an example of the current section, in document order.
fn collectExamples(
    root: Node,
    examples: *std.ArrayList(Example),
    example_ids: *std.ArrayList(u32),
    lines: LineIndex,
    allocator: std.mem.Allocator,
) !void {
    if (std.mem.eql(u8, root.tagName(), "pre")) {
        try addExampleWithCaption(root, examples, example_ids, lines, allocator);
        return;
    }
    var children = root.children();
    while (children.next()) |child| {
        try collectExamples(child, examples, example_ids, lines, allocator);
    }
}

/// Registers one `<pre>` as an example. Its caption is the text of the
/// `<figcaption>` of its enclosing `<figure>`, if there is one.
fn addExampleWithCaption(
    pre: Node,
    examples: *std.ArrayList(Example),
    example_ids: *std.ArrayList(u32),
    lines: LineIndex,
    allocator: std.mem.Allocator,
) !void {
    var caption: ?[]const u8 = null;
    if (pre.parentNode()) |parent| {
        if (std.mem.eql(u8, parent.tagName(), "figure")) {
            var children = parent.children();
            while (children.next()) |child| {
                if (std.mem.eql(u8, child.tagName(), "figcaption")) {
                    caption = try ownedText(child, .{ .normalize_whitespace = true, .unescape = true }, allocator);
                    break;
                }
            }
        }
    }
    appendExample(examples, example_ids, pre, caption orelse "", lines, allocator) catch |err| {
        if (caption) |text| allocator.free(text);
        return err;
    };
}

fn appendExample(
    examples: *std.ArrayList(Example),
    example_ids: *std.ArrayList(u32),
    pre: Node,
    caption: []const u8,
    lines: LineIndex,
    allocator: std.mem.Allocator,
) !void {
    const code = try ownedText(pre, .{ .normalize_whitespace = false, .unescape = true }, allocator);
    const ordinal: u32 = @intCast(examples.items.len);
    // No errdefer: once `examples` owns `code`, a local free would double-free
    // it, and both appends below only fail on allocation exhaustion.
    try examples.append(allocator, .{
        .ordinal = ordinal,
        .code = code,
        .caption = caption,
        .kind = .other,
        .source_line = lines.lineOf(@intCast(pre.raw().name_or_text.start)),
    });
    try example_ids.append(allocator, ordinal);
}

/// Tag name of a heading element as a level, or `null` for other tags.
fn headingLevel(tag: []const u8) ?u8 {
    if (tag.len != 2 or tag[0] != 'h') return null;
    return switch (tag[1]) {
        '2' => 2,
        '3' => 3,
        '4' => 4,
        else => null,
    };
}

/// Heading prose without the generated permalink anchor: when a heading
/// opens with a link (the title anchor), its text is the title; otherwise
/// the whole heading text is used.
fn headingTitle(heading: Node, allocator: std.mem.Allocator) ![]const u8 {
    var children = heading.children();
    if (children.next()) |first| {
        if (std.mem.eql(u8, first.tagName(), "a")) {
            return ownedText(first, .{ .normalize_whitespace = true, .unescape = true }, allocator);
        }
    }
    return ownedText(heading, .{ .normalize_whitespace = true, .unescape = true }, allocator);
}

/// Entity-decoded text of a subtree. Owns the result: borrowed text is copied
/// into `allocator` storage so callers can free it uniformly.
fn ownedText(node: Node, comptime text_options: html.TextOptions, allocator: std.mem.Allocator) ![]const u8 {
    const result = try node.innerTextWithOptions(allocator, text_options);
    if (result.owned) return result.value;
    errdefer result.free(allocator);
    return try allocator.dupe(u8, result.value);
}

/// Maps byte offsets to 1-based line numbers via the source's newlines.
const LineIndex = struct {
    /// Byte offset at which each 1-based line starts.
    starts: []usize,

    fn init(allocator: std.mem.Allocator, source: []const u8) !LineIndex {
        var starts = std.ArrayList(usize).empty;
        errdefer starts.deinit(allocator);
        try starts.append(allocator, 0);
        for (source, 0..) |byte, i| {
            if (byte == '\n') try starts.append(allocator, i + 1);
        }
        return .{ .starts = try starts.toOwnedSlice(allocator) };
    }

    fn deinit(self: *LineIndex, allocator: std.mem.Allocator) void {
        allocator.free(self.starts);
    }

    /// The 1-based line containing `offset`.
    fn lineOf(self: *const LineIndex, offset: usize) usize {
        var lo: usize = 0;
        var hi = self.starts.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.starts[mid] <= offset) lo = mid + 1 else hi = mid;
        }
        return lo;
    }
};

fn readFixture(name: []const u8, allocator: std.mem.Allocator) ![]const u8 {
    var path_buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "tests/fixtures/langref/{s}", .{name});
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, allocator, .limited(64 * 1024));
}

test "langref: body excludes child sections" {
    const src = try readFixture("basic_sections.html", testing.allocator);
    defer testing.allocator.free(src);

    var r = try extract(testing.allocator, src);
    defer r.deinit();

    try testing.expectEqualStrings("parent", r.section("A").?.body);
    try testing.expectEqualStrings("child", r.section("B").?.body);

    // The h3 nests under the h2; levels mirror the tag names.
    try testing.expectEqual(@as(u8, 2), r.sections[0].level);
    try testing.expectEqual(@as(u8, 3), r.sections[1].level);
    try testing.expectEqualSlices(u32, &.{1}, r.sections[0].children);
    try testing.expectEqual(@as(usize, 0), r.sections[1].children.len);
}

test "langref: entities and code whitespace are preserved" {
    const src = try readFixture("code_preservation.html", testing.allocator);
    defer testing.allocator.free(src);

    var r = try extract(testing.allocator, src);
    defer r.deinit();

    try testing.expectEqualStrings("Root <- Expr\n    | x", r.examples[0].code);
}

test "langref: source lines use zhtml raw spans" {
    const src = try readFixture("source_lines.html", testing.allocator);
    defer testing.allocator.free(src);

    var r = try extract(testing.allocator, src);
    defer r.deinit();

    try testing.expectEqual(@as(usize, 3), r.examples[0].source_line);
    try testing.expectEqual(@as(usize, 1), r.sections[0].source_line);
}

test "langref: captions come from the enclosing figure" {
    const src = try readFixture("captioned_example.html", testing.allocator);
    defer testing.allocator.free(src);

    var r = try extract(testing.allocator, src);
    defer r.deinit();

    try testing.expectEqualStrings("hello.zig", r.examples[0].caption);
    try testing.expectEqualStrings("const x = 1 < 2;", r.examples[0].code);
    // A bare <pre> outside a figure is still an example, without caption.
    try testing.expectEqualStrings("", r.examples[1].caption);
    try testing.expectEqualStrings("$ ls", r.examples[1].code);

    // Prose stays out of the body; both examples belong to section E.
    try testing.expectEqualStrings("after", r.sections[0].body);
    try testing.expectEqualSlices(u32, &.{ 0, 1 }, r.sections[0].example_ids);
}

test "langref: nested examples belong to the enclosing section" {
    const src = try readFixture("nested_examples.html", testing.allocator);
    defer testing.allocator.free(src);

    var r = try extract(testing.allocator, src);
    defer r.deinit();

    // The reference hides examples inside table cells and list items; every
    // one of them still belongs to the section that contains the container.
    try testing.expectEqual(@as(usize, 2), r.examples.len);
    try testing.expectEqualStrings("cell code", r.examples[0].code);
    try testing.expectEqualStrings("", r.examples[0].caption);
    try testing.expectEqualStrings("list code", r.examples[1].code);
    try testing.expectEqualStrings("cap", r.examples[1].caption);
    try testing.expectEqualSlices(u32, &.{ 0, 1 }, r.sections[0].example_ids);
}

test "langref: heading titles skip permalink anchors" {
    const src = try readFixture("heading_title.html", testing.allocator);
    defer testing.allocator.free(src);

    var r = try extract(testing.allocator, src);
    defer r.deinit();

    try testing.expectEqualStrings("Title Text", r.sections[0].title);
}

test "langref: missing heading ids abort" {
    const src = try readFixture("missing_id.html", testing.allocator);
    defer testing.allocator.free(src);

    try testing.expectError(error.MissingHeadingId, extract(testing.allocator, src));
}

test "langref: duplicate heading ids abort" {
    const src = try readFixture("duplicate_id.html", testing.allocator);
    defer testing.allocator.free(src);

    try testing.expectError(error.DuplicateHeadingId, extract(testing.allocator, src));
}

test "langref: impossible heading order aborts" {
    const src = try readFixture("bad_order.html", testing.allocator);
    defer testing.allocator.free(src);

    try testing.expectError(error.ImpossibleHeadingOrder, extract(testing.allocator, src));
}

test "langref: corpus counts match the pinned manifest" {
    var c = try corpus.load("vendor/zig-0.17.1", testing.allocator);
    defer c.deinit();
    try c.verify();

    var r = try extract(testing.allocator, c.langref_html);
    defer r.deinit();

    // Counts come from manifest.json, never from hard-coded production
    // literals, so corpus drift fails here instead of silently downstream.
    try testing.expectEqual(c.manifest.counts.headings, @as(u32, @intCast(r.sections.len)));
    try testing.expectEqual(c.manifest.counts.pre_blocks, @as(u32, @intCast(r.examples.len)));

    // Every example belongs to exactly one section.
    var owned: usize = 0;
    for (r.sections) |s| owned += s.example_ids.len;
    try testing.expectEqual(r.examples.len, owned);

    try testing.expectEqual(@as(usize, 0), r.diagnostics.len);
}
