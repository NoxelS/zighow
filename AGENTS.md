# Use zighow to build zighow

Use this checkout's zighow as your first reference for Zig syntax and standard
library APIs. Before writing or reviewing an unfamiliar call, look up its
signature and check the argument order, return type, and errors.

## Get a working reference

Run commands from the repository root. If `zig-out/bin/zighow` or
`.zig-cache/knowledge.zhg` is missing, run `make graph` before editing. This
builds the CLI and indexes the bundled Zig reference and standard library
offline. Use `make graph ZIG=/path/to/zig` if Zig is outside your PATH.

## Look up the code you're changing

For example, before changing how `src/cli.zig` reads an index, check the
declaration it calls.

```sh
./zig-out/bin/zighow explain std.Io.Dir.readFileAlloc --json
```

- If you don't know the name, start with a short description, such as
  `./zig-out/bin/zighow search "growable array" --limit 3`. Pass a result's
  ID to `explain` to check its signature, aliases, and source location.
- For language rules, try `./zig-out/bin/zighow explain lang:errdefer` and
  `./zig-out/bin/zighow examples errdefer --limit 3`.
- For zighow's own behavior, read the implementation and tests. The index
  describes the bundled Zig snapshot, not this project's source tree.

If the build is broken, a lookup misses, or you're debugging search itself,
check the relevant source in `vendor/zig-*/sources.tar` or the language
reference in `vendor/zig-*/langref.html`. If the compiler disagrees, check
`zig version` and the standard library path reported by `zig env`.

## Verify your changes

- Run `make fmt-check` and `make test` after Zig changes.
- Rebuild with `make build` before trying a modified CLI. Use `make graph`
  instead when the corpus, indexer, or file format changes.
- For search changes, rerun the query that motivated the change, then run
  `make search-eval` and `make eval` against the rebuilt CLI and index.
- Run `make verify` for the full formatting, test, determinism, and offline checks.
