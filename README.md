# zighow

Offline builder for a deterministic, BM25-ready knowledge graph of the Zig
0.17.1 language reference and standard library. The output is a single
checksummed `ZHG1` artifact (`.zhg`) that later phases query without a
compiler, a network connection, or a model.

The artifact format is specified in [FORMAT.md](FORMAT.md).
The search interface is specified in [SEARCH.md](SEARCH.md).

## Requirements

- Zig **0.17.1** (`zig version` prints `0.17.1`).
  - macOS arm64: <https://ziglang.org/download/0.17.1/zig-aarch64-macos-0.17.1.tar.xz>
  - other hosts: <https://ziglang.org/download/>
- `make` for the developer interface below.

Install Zig outside the repository (for example `/tmp/zig0171` or
`~/.local/zig-0.17.1`) and put it on `PATH`, or pass it as `make ZIG=/path/to/zig`.

## Building and running

```console
$ make build                                # release binary at zig-out/bin/zighow
$ make graph                                 # build .zig-cache/knowledge.zhg
$ ./zig-out/bin/zighow build --corpus vendor/zig-0.17.1 --out knowledge.zhg
$ ./zig-out/bin/zighow inspect knowledge.zhg
$ ./zig-out/bin/zighow export knowledge.zhg  # JSON Lines
$ ./zig-out/bin/zighow search "growable array" --limit 3
$ ./zig-out/bin/zighow explain lang:Optionals
```

`zighow build` options: `--corpus DIR` (default `vendor/zig-0.17.1`),
`--out PATH` (required), `--json-report` (JSON companion report next to the
artifact), `--jsonl` (JSONL export next to the artifact), `--strict` (fail
before writing when any diagnostic is reported). `inspect` validates an
artifact and prints counts; `export` writes it as JSON Lines.

## Makefile targets

| Target | What it does |
| --- | --- |
| `make build` | Build the release binary (`OPTIMIZE`, default `ReleaseSafe`) |
| `make test` | Run unit and corpus tests (`FILTER=<substring>` isolates one test) |
| `make fmt` / `make fmt-check` | Format / check-format the Zig sources |
| `make graph` | Build `knowledge.zhg` from the vendored corpus (`CORPUS`, `OUT` overridable) |
| `make eval` | Run the golden search set (top-1 ≥60%, top-5 ≥85%) |
| `make search-eval` | Run the CLI search regression checks against the real artifact |
| `make verify` | `fmt-check`, `test`, `tests/determinism.sh`, `tests/offline.sh` |
| `make clean` | Remove `.zig-cache` and `zig-out` |

## Phase 1 scope

Phase 1 turns the pinned Zig 0.17.1 documentation corpus into one validated
artifact. From the language reference it extracts sections, grammar
productions, and their examples; from the standard library archive it parses
real Zig source with `std.zig.Ast` and extracts modules, declarations,
signatures (exact source spans), docs, examples, and typed relationships.
Curated concept nodes and guidance notes are merged in from
`knowledge/concepts.zon`. The current corpus yields **72,810 nodes and
129,426 edges** (36,556,471-byte artifact) with a BM25-ready inverted index
and CSR adjacency.

Deliberately out of scope for Phase 1: structured parameter/return-type ASTs
(signatures are exact spans), querying (Phase 2), and anything that needs a
network, a compiler at run time, or model inference.

## Performance

Measured on Apple silicon with Zig 0.17.1 `ReleaseSafe`, via
`/usr/bin/time -l ./zig-out/bin/zighow build --corpus vendor/zig-0.17.1
--out .zig-cache/knowledge.zhg` (median of three runs):

- Wall time: **~2.9 s** (target: < 60 s)
- Peak memory footprint: **~1.0 GB**, maximum resident set size ~0.9–1.0 GB
  (target: < 2 GB)
- Artifact size: **36,556,471 bytes** (target: < 80 MB)

## Determinism and the offline guarantee

Two builds of the same corpus with the same builder produce byte-identical
artifacts. `tests/determinism.sh` builds twice into distinct paths and
compares SHA-256 digests of both artifacts and both JSON reports; the known
digest of the pinned corpus build is

```console
$ shasum -a 256 .zig-cache/knowledge.zhg
a062b120eb5cea31729e64d33c23c56f627bcd61ccaa589cd3c2ed9ce8e47706  .zig-cache/knowledge.zhg
```

Nothing in the build or the binary touches the network. `tests/offline.sh`
asserts this from four angles: no runtime HTTP or network imports in the
compiled code, `path`-only dependencies in `build.zig.zon`, corpus files that
match their pinned digests, and a full build that opens no network sockets.
Both scripts run under `make verify`.

## Corpus and update policy

`vendor/zig-0.17.1/` contains `langref.html` and `sources.tar` exactly as
published for Zig 0.17.1, plus `manifest.json` (byte counts and SHA-256 pins)
and `NOTICE`. `src/corpus.zig` refuses a corpus that disagrees with the
manifest, so a truncated download or an edited page aborts the build instead
of quietly changing the artifact.

```console
$ shasum -a 256 vendor/zig-0.17.1/langref.html vendor/zig-0.17.1/sources.tar
253e0d40c3bdecdec02b19f3e19fffcd0270b1197bf86662efff2a1536a01337  vendor/zig-0.17.1/langref.html
14dd4ebe11350a8a34112fc9ed2f9948f7d0005454eba5cea582cbc07761cb73  vendor/zig-0.17.1/sources.tar
```

`scripts/update-corpus.sh` is the only thing that touches the network, and
only when a developer runs it by hand: it downloads both files, verifies them
against the pins above, and refuses to replace existing files without
`--force`. A corpus refresh for a future Zig version is a deliberate act: the
pins in the script, in `manifest.json`, and in the notices are updated in the
same commit, and the artifact digest is expected to change.

## Vendored dependencies

Both dependencies are vendored; nothing is fetched while building or running.

- `vendor/zig-0.17.1/` — the Zig 0.17.1 documentation corpus, redistributed
  unmodified under the MIT license that covers the Zig compiler, standard
  library, and documentation (see `vendor/zig-0.17.1/NOTICE`).
- `vendor/zhtml` — the zhtml HTML parser and CSS selector engine for Zig,
  MIT licensed (upstream LICENSE kept verbatim in `vendor/zhtml/LICENSE`;
  upstream package identity recorded in `vendor/zhtml/NOTICE`). Consumed only
  as a library through the
  `path` dependency `.html = .{ .path = "vendor/zhtml" }`; the trimmed tree
  and its content digest are recorded in `vendor/zhtml/NOTICE`.

## Search the graph (Phase 2)

Phase 2 adds five read-only commands that answer questions from the existing
`ZHG1` artifact — never the corpus, never the network, never a model:

```console
$ ./zig-out/bin/zighow search "growable array of u32"
$ ./zig-out/bin/zighow search std.ArrayList --mode exact
$ ./zig-out/bin/zighow search "growable array" --json
$ ./zig-out/bin/zighow explain lang:Optionals
$ ./zig-out/bin/zighow neighbors std.ArrayList
$ ./zig-out/bin/zighow path std.ArrayList builtin:type
$ ./zig-out/bin/zighow examples "read a file" --limit 5
```

Exact identifiers, aliases, and titles resolve first and outrank fuzzy text;
everything else is BM25F over the index's per-field postings (`k1 = 1.2`,
`b = 0.75`, field weights title 3.0, qualified_name 2.5, alias 2.0, summary
1.5, body 1.0, code 1.2) with explainable exact, phrase, coverage,
document-prior, and query-class routing boosts. Example hits collapse into their
owner in the main list (shown as `examples: N` / `representative: ...`), and
`--mode exact --expand` still returns the exact target followed by its bounded
one-hop context. `--json` emits a stable envelope for agents;
`--explain` prints the score components. `make eval` runs the 60-case golden
set (the gate is 60% top-1 / 85% top-5; the current frozen build is below both,
see [SEARCH.md](SEARCH.md#ranking-quality-on-the-golden-set)) and
`make search-eval` runs the CLI regression checks against
`.zig-cache/knowledge.zhg`. `tests/search-eval.sh` builds the binary only when it
is missing, so run `make build` first after changing `src/search/`.

Query classes, the exact scoring formula with final constants, JSON schemas,
exit codes, measured performance, and limitations are documented in
[SEARCH.md](SEARCH.md).

## Layout

| Path | Responsibility |
| --- | --- |
| `src/main.zig` | Process entry point: turns the process environment into a CLI call |
| `src/cli.zig` | Argument handling, usage text, exit codes |
| `src/corpus.zig` | Loads the vendored corpus and verifies it against its manifest |
| `src/langref.zig`, `src/grammar.zig`, `src/guidance.zig` | Language-reference extraction |
| `src/zigscan/`, `src/stdlib.zig` | Zig source scanning and stdlib extraction |
| `src/graph.zig`, `src/index.zig` | Typed graph assembly and the BM25 index |
| `src/zhg.zig`, `src/report.zig`, `src/pipeline.zig` | ZHG1 serializer, reports, build pipeline |
| `src/search/` | Phase 2 query parsing, BM25F scoring, graph views, rendering |
| `src/eval.zig` | Golden-set evaluation binary (`zighow-eval`) |
| [SEARCH.md](SEARCH.md) | Search contract: query classes, formula, JSON, limits |
| `vendor/zig-0.17.1/` | Pinned Zig 0.17.1 documentation corpus |
| `vendor/zhtml/` | Pinned upstream HTML parser, MIT |
| `tests/` | Fixture corpora, golden search set, and verification scripts |
| `scripts/update-corpus.sh` | Development-only corpus refresher; never used by the build |
