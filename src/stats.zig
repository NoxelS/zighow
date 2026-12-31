//! Counters for one assembly run, shared by the assembler and the serializer.
//!
//! The struct lives here, rather than inside `stdlib.zig`, so the serializer
//! (`zhg.zig`) can name the type without importing the whole extraction
//! stack; `stdlib.zig` re-exports it as `stdlib.BuildStats`.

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
