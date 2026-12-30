# zighow

Offline builder for a deterministic, BM25-ready knowledge graph of the Zig
0.17.1 language reference and standard library. The output is a single
checksummed `ZHG1` artifact (`.zhg`) that later phases query without a compiler,
a network connection, or a model.

## Requirements

- Zig **0.17.1** (`zig version` prints `0.17.1`).
  - macOS arm64: <https://ziglang.org/download/0.17.1/zig-aarch64-macos-0.17.1.tar.xz>
  - other hosts: <https://ziglang.org/download/>
- `make` for the developer interface below.

Install Zig outside the repository (for example `/tmp/zig0171` or
`~/.local/zig-0.17.1`) and put it on `PATH`, or pass it as `make ZIG=/path/to/zig`.

## Developer interface

```console
$ make help
make build   Build the release binary
make test    Run unit and corpus tests
make fmt     Format Zig sources
make graph   Build knowledge.zhg from the vendored corpus
make verify  Run tests, formatting, determinism, and offline checks
```

`make test FILTER=<substring>` forwards `-Dtest-filter=<substring>` to every
test binary, which is how a single test gets isolated. `OPTIMIZE` (default
`ReleaseSafe`), `CORPUS`, and `OUT` are overridable too.

`make graph` and `make verify` are wired to the commands and checks that later
tasks add; until those land they fail with an actionable error rather than
silently doing nothing.

## Layout

| Path | Responsibility |
| --- | --- |
| `src/main.zig` | Process entry point: turns the process environment into a CLI call |
| `src/cli.zig` | Argument handling, usage text, exit codes |
| `src/corpus.zig` | Loads the vendored corpus and verifies it against its manifest |
| `vendor/zig-0.17.1/` | Pinned Zig 0.17.1 documentation corpus (`manifest.json`, `NOTICE`) |
| `vendor/zhtml/` | Pinned upstream HTML parser, MIT, consumed as a `path` dependency |
| `scripts/update-corpus.sh` | Development-only corpus refresher; never used by the build |

## Corpus and the offline guarantee

`vendor/zig-0.17.1/` contains `langref.html` and `sources.tar` exactly as
published for Zig 0.17.1. `manifest.json` pins each file's byte count and
SHA-256, and `src/corpus.zig` refuses a corpus that disagrees with it, so a
truncated download, a locally edited reference, or a documentation page
regenerated upstream aborts the build instead of quietly changing the artifact.

```console
$ shasum -a 256 vendor/zig-0.17.1/langref.html vendor/zig-0.17.1/sources.tar
253e0d40c3bdecdec02b19f3e19fffcd0270b1197bf86662efff2a1536a01337  vendor/zig-0.17.1/langref.html
14dd4ebe11350a8a34112fc9ed2f9948f7d0005454eba5cea582cbc07761cb73  vendor/zig-0.17.1/sources.tar
```

Both dependencies are vendored: the Zig standard library and `vendor/zhtml`,
which `build.zig.zon` declares as a `path` dependency. Nothing is fetched while
building or running, and `vendor/zig-0.17.1/NOTICE` and `vendor/zhtml/NOTICE`
record where each vendored tree came from.

`scripts/update-corpus.sh` is the only thing that touches the network, and only
when a developer runs it by hand. It downloads both files, verifies them against
the pins above, and refuses to replace existing files without `--force`.

## Status

Phase 1 is in progress. The CLI currently understands `--help` and rejects
everything else with exit code `2`; the `build` command arrives with the graph
writer.
