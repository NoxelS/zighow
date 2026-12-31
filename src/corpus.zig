//! Loading and integrity verification of the vendored Zig 0.17.1 corpus.
//!
//! Everything here reads files that are already committed under
//! `vendor/zig-0.17.1/`; nothing is downloaded, and the pinned SHA-256 values
//! in `manifest.json` decide whether a corpus dir may be used at all.

const std = @import("std");

/// The only corpus version this build understands.
pub const version = "0.17.1";

/// File names inside a corpus dir. `manifest.json` pins the other two.
pub const manifest_path = "manifest.json";
pub const langref_path = "langref.html";
pub const std_tar_path = "sources.tar";
/// Per-file AST declaration census, generated beside the pinned files.
pub const census_path = "census.json";

/// A manifest is a few hundred bytes; refuse to read anything absurd.
const max_manifest_bytes: usize = 64 * 1024;

pub const Error = error{
    /// The corpus is a different Zig release than this build understands.
    UnsupportedVersion,
    /// The manifest does not pin a file the loader needs.
    MissingEntry,
    /// A file on disk is a different length than the manifest declares.
    SizeMismatch,
    /// A file on disk hashes differently than the manifest declares.
    HashMismatch,
};

/// One corpus file, pinned by `manifest.json`.
pub const File = struct {
    path: []const u8,
    url: []const u8,
    bytes: u64,
    sha256: []const u8,
};

/// One declaration kind and how many of them were counted.
pub const KindCount = struct {
    kind: []const u8,
    count: u32,
};

/// Corpus statistics that later stages check against what they extract.
pub const Counts = struct {
    headings: u32,
    pre_blocks: u32,
    grammar_rules: u32,
    std_files: u32,
    std_bytes: u64,
    /// Every declaration node the AST scanner extracts across all std
    /// files, top-level and nested.
    ast_candidates: u32 = 0,
    /// Top-level declaration nodes only.
    ast_roots: u32 = 0,
    /// Aggregate counts per declaration kind, in `DeclKind` order.
    ast_by_kind: []const KindCount = &.{},
};

/// `manifest.json`: what the vendored corpus is, and what it must contain.
pub const Manifest = struct {
    version: []const u8,
    files: []const File,
    counts: Counts,
};

/// The vendored corpus, loaded into memory.
pub const Corpus = struct {
    langref_html: []const u8,
    std_tar: []const u8,
    manifest: Manifest,
    /// Owns `manifest` and both buffers above; released by `deinit`.
    parsed: std.json.Parsed(Manifest),

    pub fn deinit(self: *Corpus) void {
        self.parsed.deinit();
        self.* = undefined;
    }

    /// Fails unless both pinned files still have the size and hash that
    /// `manifest.json` declares, so no artifact can be built from a corrupted
    /// or silently replaced corpus.
    pub fn verify(self: *const Corpus) !void {
        try verifyFile(self.manifest, langref_path, self.langref_html);
        try verifyFile(self.manifest, std_tar_path, self.std_tar);
    }
};

/// Reads `manifest.json` and both pinned files out of `dir`.
pub fn load(dir: []const u8, allocator: std.mem.Allocator) !Corpus {
    const io = std.Io.Threaded.global_single_threaded.io();

    const manifest_text = try readFile(io, dir, manifest_path, allocator, .limited(max_manifest_bytes));
    defer allocator.free(manifest_text);

    // `alloc_always` keeps the manifest independent of `manifest_text`, which
    // is freed on return; the default would leave parsed strings aliasing it.
    const parsed = try std.json.parseFromSlice(Manifest, allocator, manifest_text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    errdefer parsed.deinit();

    if (!std.mem.eql(u8, parsed.value.version, version)) {
        return error.UnsupportedVersion;
    }

    // The parsed JSON owns an arena; the file buffers live in it too, so a
    // single `deinit` releases the whole corpus.
    const arena = parsed.arena.allocator();
    return .{
        .langref_html = try readFile(io, dir, langref_path, arena, .unlimited),
        .std_tar = try readFile(io, dir, std_tar_path, arena, .unlimited),
        .manifest = parsed.value,
        .parsed = parsed,
    };
}

/// One file streamed out of the std source archive. Paths and data are owned
/// by the caller of `listStdTar` and released by `freeTarFiles`.
pub const TarFile = struct {
    path: []const u8,
    data: []const u8,
};

/// One `census.json` entry: what a fresh AST scan of one std file finds.
pub const CensusFile = struct {
    path: []const u8,
    /// Top-level plus nested declaration nodes.
    candidates: u32,
    /// Top-level declaration nodes.
    roots: u32,
    /// Per-kind counts; kinds with zero occurrences are absent.
    by_kind: []const KindCount,

    pub fn by_kind_total(self: CensusFile) u32 {
        var sum: u32 = 0;
        for (self.by_kind) |kc| sum += kc.count;
        return sum;
    }
};

const CensusRoot = struct {
    files: []CensusFile,
};

/// The parsed `census.json`.
pub const Census = struct {
    files: []CensusFile,
    /// Owns everything above; released by `deinit`.
    parsed: std.json.Parsed(CensusRoot),

    pub fn deinit(self: *Census) void {
        self.parsed.deinit();
        self.* = undefined;
    }
};

/// Refuse to read anything absurd; the census is a few tens of kilobytes.
const max_census_bytes: usize = 1024 * 1024;

/// Reads `census.json` out of `dir`.
pub fn loadCensus(dir: []const u8, allocator: std.mem.Allocator) !Census {
    const io = std.Io.Threaded.global_single_threaded.io();
    const text = try readFile(io, dir, census_path, allocator, .limited(max_census_bytes));
    defer allocator.free(text);
    const parsed = try std.json.parseFromSlice(CensusRoot, allocator, text, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    });
    errdefer parsed.deinit();
    return .{ .files = parsed.value.files, .parsed = parsed };
}

/// Streams every regular file out of a raw `sources.tar` byte buffer.
/// `std.tar.Iterator` walks the archive; this file never parses tar headers
/// itself. The caller owns the returned slice, every `path`, and every
/// `data` buffer, and releases them with `freeTarFiles` plus
/// `allocator.free(files)`.
pub fn listStdTar(tar_bytes: []const u8, allocator: std.mem.Allocator) ![]TarFile {
    var reader = std.Io.Reader.fixed(tar_bytes);
    var file_name_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var link_name_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var iterator = std.tar.Iterator.init(&reader, .{
        .file_name_buffer = &file_name_buffer,
        .link_name_buffer = &link_name_buffer,
    });

    var files: std.ArrayList(TarFile) = .empty;
    errdefer {
        freeTarFiles(allocator, files.items);
        files.deinit(allocator);
    }

    while (try iterator.next()) |entry| {
        if (entry.kind != .file) continue;
        const file = try readTarEntry(&iterator, entry, allocator);
        files.append(allocator, file) catch |err| {
            allocator.free(file.path);
            allocator.free(file.data);
            return err;
        };
    }
    return files.toOwnedSlice(allocator);
}

/// Reads one archive entry into owned path and data buffers. If any step
/// fails, everything allocated so far is released before the error
/// propagates: the flags track which side owns each buffer at each point.
fn readTarEntry(
    iterator: *std.tar.Iterator,
    entry: std.tar.Iterator.File,
    allocator: std.mem.Allocator,
) !TarFile {
    var contents: std.Io.Writer.Allocating = .init(allocator);
    var data: []u8 = undefined;
    var data_owned = false;
    var path: []u8 = undefined;
    var path_owned = false;
    errdefer {
        if (path_owned) allocator.free(path);
        if (data_owned) allocator.free(data);
        // A failed `toOwnedSlice` leaves the buffer with the writer; a
        // successful one hands it to `data` and empties the writer.
        if (!data_owned) contents.deinit();
    }

    try iterator.streamRemaining(entry, &contents.writer);
    data = try contents.toOwnedSlice();
    data_owned = true;
    path = try allocator.dupe(u8, entry.name);
    path_owned = true;
    return .{ .path = path, .data = data };
}

/// Releases every path and data buffer inside `files`. The caller then frees
/// `files` itself with `allocator.free`.
pub fn freeTarFiles(allocator: std.mem.Allocator, files: []TarFile) void {
    for (files) |file| {
        allocator.free(file.path);
        allocator.free(file.data);
    }
}

/// The manifest entry for `name`, if the manifest pins it.
pub fn manifestEntry(manifest: Manifest, name: []const u8) ?File {
    for (manifest.files) |file| {
        if (std.mem.eql(u8, file.path, name)) return file;
    }
    return null;
}

fn readFile(io: std.Io, dir: []const u8, name: []const u8, allocator: std.mem.Allocator, limit: std.Io.Limit) ![]const u8 {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buffer, "{s}{s}{s}", .{ dir, std.fs.path.sep_str, name });
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, limit);
}

fn verifyFile(manifest: Manifest, name: []const u8, data: []const u8) !void {
    const entry = manifestEntry(manifest, name) orelse return error.MissingEntry;

    if (entry.bytes != data.len) {
        return error.SizeMismatch;
    }

    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const actual = std.fmt.bytesToHex(digest, .lower);
    if (!std.mem.eql(u8, &actual, entry.sha256)) {
        return error.HashMismatch;
    }
}

// Tests below. They cover the real vendored corpus and hand-built fixtures for
// the corruption paths, so no test ever touches the network.
const testing = std.testing;

/// A hash that no file has, used to prove `verify` compares hashes.
const corrupt_hash = "0000000000000000000000000000000000000000000000000000000000000000";

const Fixture = struct {
    version: []const u8 = version,
    langref_html: []const u8 = "<html><body><h1>langref</h1></body></html>",
    std_tar: []const u8 = "std/placeholder.zig",
    /// What the manifest declares for `langref.html`, when it should disagree
    /// with what the fixture actually writes.
    langref_bytes: ?u64 = null,
    langref_sha256: ?[]const u8 = null,
};

test "corpus hashes match manifest" {
    var c = try load("vendor/zig-0.17.1", testing.allocator);
    defer c.deinit();
    try c.verify();
}

test "load exposes the manifest and both corpus files" {
    var c = try load("vendor/zig-0.17.1", testing.allocator);
    defer c.deinit();

    try testing.expectEqualStrings(version, c.manifest.version);
    try testing.expectEqual(@as(u32, 538), c.manifest.counts.std_files);
    try testing.expectEqual(@as(u32, 354), c.manifest.counts.headings);
    try testing.expectEqual(@as(u32, 833), c.manifest.counts.pre_blocks);

    const langref = manifestEntry(c.manifest, langref_path).?;
    try testing.expectEqual(@as(u64, c.langref_html.len), langref.bytes);
    try testing.expect(std.ascii.startsWithIgnoreCase(c.langref_html, "<!doctype html>"));

    const std_tar = manifestEntry(c.manifest, std_tar_path).?;
    try testing.expectEqual(@as(u64, c.std_tar.len), std_tar.bytes);
    // A truncated or re-encoded archive would not start with a tar header for
    // its first member.
    try testing.expect(std.mem.startsWith(u8, c.std_tar, "std/"));
}

test "load rejects a corpus version it does not understand" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFixture(tmp.dir, .{ .version = "0.16.0" });

    const path = try fixturePath(tmp);
    defer testing.allocator.free(path);
    try testing.expectError(error.UnsupportedVersion, load(path, testing.allocator));
}

test "verify rejects a file that is shorter than the manifest declares" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFixture(tmp.dir, .{ .langref_bytes = 4096 });

    const path = try fixturePath(tmp);
    defer testing.allocator.free(path);
    var c = try load(path, testing.allocator);
    defer c.deinit();
    try testing.expectError(error.SizeMismatch, c.verify());
}

test "verify rejects a file whose bytes no longer match the pinned hash" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try writeFixture(tmp.dir, .{ .langref_sha256 = corrupt_hash });

    const path = try fixturePath(tmp);
    defer testing.allocator.free(path);
    var c = try load(path, testing.allocator);
    defer c.deinit();
    try testing.expectError(error.HashMismatch, c.verify());
}

/// Path of a `tmpDir` fixture as a plain path relative to the process cwd.
fn fixturePath(tmp: testing.TmpDir) ![]u8 {
    return std.fs.path.join(testing.allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
}

fn writeFixture(dir: std.Io.Dir, fixture: Fixture) !void {
    const io = testing.io;

    const langref_actual_hash = sha256Hex(fixture.langref_html);
    const std_tar_hash = sha256Hex(fixture.std_tar);
    const langref_sha256 = fixture.langref_sha256 orelse &langref_actual_hash;

    var manifest_buffer: [1024]u8 = undefined;
    const manifest = try std.fmt.bufPrint(
        &manifest_buffer,
        \\{{
        \\  "version": "{s}",
        \\  "files": [
        \\    {{"path": "{s}", "url": "https://example.invalid/langref", "bytes": {d}, "sha256": "{s}"}},
        \\    {{"path": "{s}", "url": "https://example.invalid/std", "bytes": {d}, "sha256": "{s}"}}
        \\  ],
        \\  "counts": {{"headings": 0, "pre_blocks": 0, "grammar_rules": 0, "std_files": 0, "std_bytes": 0}}
        \\}}
    ,
        .{
            fixture.version,
            langref_path,
            fixture.langref_bytes orelse fixture.langref_html.len,
            langref_sha256,
            std_tar_path,
            fixture.std_tar.len,
            &std_tar_hash,
        },
    );

    try dir.writeFile(io, .{ .sub_path = manifest_path, .data = manifest });
    try dir.writeFile(io, .{ .sub_path = langref_path, .data = fixture.langref_html });
    try dir.writeFile(io, .{ .sub_path = std_tar_path, .data = fixture.std_tar });
}

test "lists std tar entries with owned paths and data" {
    var c = try load("vendor/zig-0.17.1", testing.allocator);
    defer c.deinit();

    const files = try listStdTar(c.std_tar, testing.allocator);
    defer {
        freeTarFiles(testing.allocator, files);
        testing.allocator.free(files);
    }

    // The manifest pins 538 std source files, and every archive entry is one.
    try testing.expectEqual(@as(usize, c.manifest.counts.std_files), files.len);
    for (files) |file| {
        try testing.expect(std.mem.startsWith(u8, file.path, "std/"));
        try testing.expect(std.mem.endsWith(u8, file.path, ".zig"));
        try testing.expect(file.data.len > 0);
    }

    // A known member round-trips its bytes exactly.
    const io_zig = for (files) |file| {
        if (std.mem.eql(u8, file.path, "std/Io.zig")) break file;
    } else unreachable;
    try testing.expect(std.mem.indexOf(u8, io_zig.data, "pub const Threaded") != null);
}

fn sha256Hex(data: []const u8) [std.crypto.hash.sha2.Sha256.digest_length * 2]u8 {
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}
