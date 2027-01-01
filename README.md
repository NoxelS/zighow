# zighow

**You know what you want to do. What does Zig call it?**

zighow lets you and your coding agent search the Zig language reference and
standard library offline. Describe a task in plain English. Get the signature
and source location in your terminal, or use `--json` for structured results.

![Running zighow search "hash map with string keys" --limit 1 finds pub fn StringHashMap(comptime V: type) type at std/hash_map.zig:64.](assets/lookup.svg)

Writing a word counter? `StringHashMap` already knows the keys are strings.
You only need to choose a type for the count, `V` in the signature above.

```zig
const WordCounts = std.StringHashMap(usize);
```

[Try it](#try-it) · [Give it to your agent](#give-it-to-your-agent) · [Search reference](SEARCH.md)

## Try it

On macOS or Linux, you'll need `make` and [Zig](https://ziglang.org/download/)
on your `PATH`. Check [build.zig.zon](build.zig.zon) for the minimum compiler version.

```sh
git clone https://github.com/NoxelS/zighow.git
cd zighow
make graph
./zig-out/bin/zighow search "hash map with string keys" --limit 1
./zig-out/bin/zighow explain std.hash_map.StringHashMap
```

The last command shows how the declaration in `std.hash_map` is exported as
`std.StringHashMap`.

`make graph` builds the CLI and indexes the Zig docs and source bundled with
this repository. After cloning, you can build and search offline. All you need
for lookups is the binary and one index file, `.zig-cache/knowledge.zhg`.

## Coming from another language?

If you're used to RAII in C++, you can start with that term and follow the
links to the two Zig keywords that handle cleanup.

```console
$ ./zig-out/bin/zighow search RAII --limit 1
concept:RAII  (concept)  score 26.766
  Resource acquisition is initialization: defer and errdefer release resources on scope exit.
  knowledge/concepts.zon
  concept_map -> lang:defer
  concept_map -> lang:errdefer
```

Say you're allocating a buffer to return to the caller. A `defer` would free it
even on success. Look up `errdefer` to see how to free it only on error.

```sh
./zig-out/bin/zighow examples errdefer --limit 1
```

| If you want to… | Run from the repository root |
| --- | --- |
| Find an API by description | `./zig-out/bin/zighow search "growable array" --limit 3` |
| Check an exact name | `./zig-out/bin/zighow search std.ArrayList --mode exact` |
| Look up a language rule | `./zig-out/bin/zighow explain lang:Optionals` |
| Explore related entries | `./zig-out/bin/zighow neighbors lang:errdefer` |
| Trace a connection | `./zig-out/bin/zighow path concept:RAII lang:errdefer` |

## Give it to your agent

When an agent suggests a Zig API you don't recognize, ask it to show you the
declaration. It can run `zighow explain` in the same shell it uses to build your
project. The lookup needs no server, API key, or model.

To use zighow from another project, install both files and make sure
`~/.local/bin` is on your `PATH`.

```sh
mkdir -p ~/.local/bin ~/.local/share/zighow
install -m 755 zig-out/bin/zighow ~/.local/bin/zighow
install -m 644 .zig-cache/knowledge.zhg ~/.local/share/zighow/knowledge.zhg
zighow explain std.StringHashMap --json --artifact ~/.local/share/zighow/knowledge.zhg
```

Add this to your Zig project's `AGENTS.md` so the agent knows where to look.

```markdown
## Zig reference

Before using an unfamiliar Zig API, check it locally. Append
`--artifact ~/.local/share/zighow/knowledge.zhg` to each command.

- Find candidates with `zighow search "<task>" --limit 3 --json`.
- Check the signature, aliases, and source line with `zighow explain <id> --json`.
- Look up usage patterns with `zighow examples "<topic>" --limit 3 --json`.

If a result is missing or conflicts with the project's toolchain, check the
project's Zig sources or reference. Run the project's tests after editing.
```

## Under the hood

zighow links language rules, standard library declarations, examples, and
concepts in a searchable graph. Exact names and aliases come first. For
descriptions, it ranks matches across names, documentation, and code using
BM25F. Add `--explain` to a search to see why a result ranked where it did.

The index is checksummed and reproducible. It reflects the bundled Zig
snapshot, even if you switch compilers. To check the snapshot and index statistics,
run `./zig-out/bin/zighow inspect .zig-cache/knowledge.zhg`.

[SEARCH.md](SEARCH.md) covers filters, ranking, JSON output, and exit codes.
[FORMAT.md](FORMAT.md) documents the binary index. Run `make help` for build
targets, `make eval` to measure search quality, or `make verify` for formatting,
tests, reproducibility, and offline checks.

## License

[MIT](LICENSE). The bundled Zig sources and `vendor/zhtml` retain their upstream
MIT notices.
