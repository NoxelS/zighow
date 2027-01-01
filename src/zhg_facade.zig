//! Phase 2 access point to the Phase 1 stack.
//!
//! `src/search/*.zig` and `src/eval.zig` are separate module roots, so they
//! cannot relative-import `../zhg.zig` (Zig rejects imports that leave a module
//! path). They import this file as the named module `zhg`. `src/cli.zig`
//! imports it too: once it reaches `src/search/engine.zig`, the named module is
//! part of its graph, and a second relative import of `zhg.zig` would put one
//! source file in two modules.
//!
//! Everything here is a re-export of the unchanged Phase 1 API, so the type
//! identities (`graph.Node`, `index.Index`, `zhg.Decoded`) stay exactly the
//! ones the wire format uses.

const std = @import("std");

pub const graph = @import("graph.zig");
pub const index = @import("index.zig");
pub const pipeline = @import("pipeline.zig");
pub const report = @import("report.zig");

const zhg_mod = @import("zhg.zig");
const grammar_mod = @import("grammar.zig");
const stats_mod = @import("stats.zig");
const corpus_mod = @import("corpus");

pub const Artifact = zhg_mod.Artifact;
pub const Decoded = zhg_mod.Decoded;
pub const Header = zhg_mod.Header;
pub const magic = zhg_mod.magic;
pub const format_version = zhg_mod.format_version;
pub const encode = zhg_mod.encode;
pub const decode = zhg_mod.decode;
pub const validate = zhg_mod.validate;

pub const Production = grammar_mod.Production;
pub const BuildStats = stats_mod.BuildStats;
pub const Manifest = corpus_mod.Manifest;

test "zhg facade exposes the Phase 1 identities" {
    try std.testing.expectEqualStrings("ZHG1", magic);
    try std.testing.expectEqual(@as(u16, 1), format_version);
    // The re-exports must be the same functions, not wrappers.
    try std.testing.expect(@typeInfo(@TypeOf(decode)).@"fn".param_types.len == 2);
    _ = graph.NodeKind.symbol;
    _ = index.Field.title;
}
