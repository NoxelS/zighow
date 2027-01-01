# zighow

**An offline, deterministic knowledge graph for the Zig 0.17.1 language and standard library made for agents.**

zighow is for AI coding agents that don't know Zig. It's a quick offline way to
check how the language and standard library work: language rules, exact
signatures, examples, and best-practice notes. Agents can look things up before
writing or reviewing Zig code instead of relying on memory or a web search.

It turns the official Zig docs into one immutable, checksummed `ZHG1`
artifact (`.zhg`). The graph holds language-reference sections, grammar rules,
standard-library modules and declarations, exact source spans, docs, examples,
and typed relationships, plus a BM25 inverted index. Queries read that one file,
so there's no compiler, network, database, or model involved.

## Highlights

- Offline: nothing gets fetched while building or querying.
- Deterministic: same corpus in, same bytes out.
- Self-contained: one artifact, no server or database.
- Easy to parse: stable `--json` output and documented exit codes.
- Fast: about 3 seconds for the full corpus on Apple silicon.

## For AI agents

zighow is mainly for coding agents that don't know Zig. Check it whenever
you're unsure how the language or standard library behaves, rather than
guessing:

![An agent querying zighow for exact Zig APIs before implementation](assets/agent-uses-zighow.png)

```console
$ zighow search "read a file" --limit 5 --json
$ zighow search std.ArrayList --mode exact
$ zighow explain std.ArrayList
$ zighow examples "error handling"
```

Exact identifiers come first. Everything else is ranked with BM25F. `explain`
gives you one node's docs, exact source span, examples, and relationships, and
`--json` returns the same JSON shape every time. Trust the returned spans and
examples over remembered Zig code.

## Requirements

You'll need:

- [Zig](https://ziglang.org/download/) **0.17.1**. Check with `zig version`.
- `make` for the commands below.
- macOS or Linux.

Keep Zig outside the repository (`~/.local/zig-0.17.1` works fine) and put it
on `PATH`, or point make at it: `make ZIG=/path/to/zig`.

## Install

Clone it and build the binary and the graph:

```console
$ git clone https://github.com/NoxelS/zighow.git
$ cd zighow
$ make build
$ make graph
```

`make build` leaves the binary at `zig-out/bin/zighow`, and `make graph` writes
the artifact to `.zig-cache/knowledge.zhg`. Both work right there in the repo.
To use the binary from anywhere, pass `--artifact /path/to/knowledge.zhg` or
install both files:

```console
$ mkdir -p ~/.local/bin ~/.local/share/zighow
$ install -m 755 zig-out/bin/zighow ~/.local/bin/zighow
$ install -m 644 .zig-cache/knowledge.zhg ~/.local/share/zighow/knowledge.zhg
$ zighow search "growable array" --artifact ~/.local/share/zighow/knowledge.zhg
```

Make sure `~/.local/bin` is on your `PATH`.

## Usage

A few examples:

```console
$ ./zig-out/bin/zighow search "growable array of u32" --limit 3
$ ./zig-out/bin/zighow search std.ArrayList --mode exact
$ ./zig-out/bin/zighow explain lang:Optionals
$ ./zig-out/bin/zighow neighbors std.ArrayList --depth 1
$ ./zig-out/bin/zighow path std.ArrayList builtin:type
$ ./zig-out/bin/zighow examples "read a file" --limit 5
```

| Command | Purpose |
| --- | --- |
| `build` | Build a `ZHG1` artifact from the vendored corpus |
| `inspect` | Validate an artifact and print counts and diagnostics |
| `export` | Write an artifact as JSON Lines |
| `search` | Search with exact, phrase, and BM25F ranking |
| `explain` | Show everything known about one node |
| `neighbors` | List graph neighbours in both directions |
| `path` | Find the shortest path between two nodes |
| `examples` | Search only example nodes |

Add `--json` for machine-readable output, `--explain` for score details, or
`--help` for every option. Query commands read `.zig-cache/knowledge.zhg` by
default. Use `--artifact PATH` to point them elsewhere.

## AGENTS.md for Zig projects

If you're setting up a Zig repo for agents, add an `AGENTS.md` at the root. It's
the project's instructions to the agent, and it should say:

1. Toolchain: which Zig version, plus the build, test, format, and docs
   commands.
2. Reference location: where the zighow artifact is and how to call it.
   Mention `--artifact PATH` if it's not in the default place, and `make graph`
   to build it.
3. When to use it: before touching unfamiliar standard-library APIs,
   syntax, idioms, or build settings, and whenever the agent isn't sure about
   Zig semantics.
4. How to look things up: search first, resolve with `explain` or
   `--mode exact`, grab a pattern from `examples`, then implement and run the
   build and tests.
5. What counts as evidence: don't invent names, signatures, or behaviour.
   Cite zighow nodes or source spans. If nothing relevant comes back, stop and
   ask or check the pinned official docs.
6. What to do if it's missing: build the artifact with `make graph`. Never
   guess or fetch docs from the network.

A minimal `AGENTS.md` section for a Zig project:

```markdown
## Zig reference: zighow

This project targets Zig 0.17.1. Before using a language feature or
standard-library API you're not sure about, ask zighow instead of relying on
memory:

- `zighow search "<question>" --limit 5`: find relevant nodes.
- `zighow search <identifier> --mode exact`: resolve a known name.
- `zighow explain <node>`: docs, exact signature, examples, relationships.
- `zighow examples "<task>" --limit 5`: worked examples for a task.

Add `--json` for structured output. The graph lives at
`.zig-cache/knowledge.zhg`. Pass `--artifact PATH` if it's elsewhere, or build
it with `make graph`.

If zighow has nothing relevant, don't invent an API: ask or check the pinned
Zig documentation. After implementing, run `zig build test`.
```

## Development

```console
$ make help       # list targets
$ make test       # unit and corpus tests
$ make verify     # formatting, tests, determinism, and offline checks
$ make fmt        # format Zig sources
$ make eval       # golden search-set evaluation
```

`make test FILTER=<substring>` runs a single test. The corpus is pinned by
SHA-256 in `vendor/zig-0.17.1/manifest.json`, and the build refuses files that
don't match. `scripts/update-corpus.sh` is the only thing that touches the
network, and only when a maintainer runs it by hand.

## Documentation

- [FORMAT.md](FORMAT.md): the `ZHG1` artifact format.
- [SEARCH.md](SEARCH.md): query classes, ranking, JSON schemas, and limits.

## License

MIT. See [LICENSE](LICENSE). The vendored Zig corpus and `vendor/zhtml` keep
their upstream MIT notices.
