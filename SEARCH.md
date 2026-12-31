# Searching the zighow knowledge graph (Phase 2)

Phase 2 adds five read-only commands on top of the Phase 1 `ZHG1` artifact:

```text
zighow search QUERY [--limit N] [--kind KIND[,KIND]] [--module PREFIX]
                    [--mode auto|exact|bm25] [--json] [--explain] [--expand]
zighow explain NODE [--json]
zighow neighbors NODE [--depth N] [--edge KIND[,KIND]] [--json]
zighow path FROM TO [--max-depth N] [--json]
zighow examples QUERY [--limit N] [--json]
```

Every command decodes the artifact named by `--artifact` (default
`.zig-cache/knowledge.zhg`), answers from it, and exits. There is no server, no
daemon, no database, and **no corpus read at query time**: the only input is the
artifact byte slice.

The current artifact contains **72,810 nodes**, **129,426 edges**, and
**165,870 index terms** (36,556,471 bytes).

## Quick start

```console
$ ./zig-out/bin/zighow search "growable array" --limit 3
std.ArrayList  (symbol)  score 13.653
  pub fn ArrayList(comptime T: type) type
  std/std.zig:52
  "A contiguous, growable list of items in memory. This is a wrapper around a"
  uses_type -> builtin:type
  returns -> builtin:type
  contains <- std

std.array_list  (module)  score 13.377
  std/array_list.zig:1
  contains -> std.array_list.std
  contains -> std.array_list.debug
  contains -> std.array_list.assert

std.array_hash_map  (module)  score 13.284
  std/array_hash_map.zig:1
  contains -> std.array_hash_map.std
  contains -> std.array_hash_map.debug
  contains -> std.array_hash_map.assert
```

Exact identifiers outrank fuzzy hits: the resolved target is emitted first and
carries `"exact": true` in JSON.

```console
$ ./zig-out/bin/zighow search std.ArrayList --limit 1
std.ArrayList  (symbol)  score 27.576
  pub fn ArrayList(comptime T: type) type
  std/std.zig:52
  "A contiguous, growable list of items in memory. This is a wrapper around a"
  uses_type -> builtin:type
  returns -> builtin:type
  contains <- std
```

Machine-readable output is stable:

```console
$ ./zig-out/bin/zighow search "growable array" --limit 1 --json
{"query":"growable array","class":"natural_language","mode":"auto","total":1,"hits":[{"id":"std.ArrayList","kind":"symbol","title":"ArrayList","score":13.653160095214844,"exact":false,"matched_fields":["title","qualified_name","alias","summary","body","code"],"source":{"path":"std/std.zig","line":52,"url":null},"snippet":"A contiguous, growable list of items in memory. This is a wrapper around a","aliases":["std.ArrayListUnmanaged"]}]}
```

## Query classes and routing

`--mode auto` (the default) always does both steps: it tries an exact target
first and always runs BM25F, then merges the two. `--mode exact` returns only
the resolved target — unless `--expand` is also passed, in which case the exact
target is still hit 1 and is followed by its bounded one-hop context (4 per
parent, 12 total, each at `0.5 ×` the parent's score). `--mode bm25` skips
exact resolution entirely.

### Exact resolution

`resolveExact` trims surrounding ASCII whitespace and looks up, in order:

1. the canonical node id (exact, case-sensitive),
2. the export alias namespace (exact, case-sensitive),
3. an exact, case-sensitive **title** match (linear scan in node insertion
   order, first match wins).

An exact target is emitted first in `auto` mode, carries `exact = true`, and
still contributes its BM25F score. In `exact` mode a hit's score is the exact
boost (`8.0`) and `matched_fields` is empty; a miss prints `no results` and
still exits `0`. Filters apply to the exact target too.

`search` uses a class-aware wrapper around this order: a `builtin`-class query
(`@intCast`) first looks for the `builtin:@intCast` id and prefers it over a
language-reference node that shares the bare name. Every other class uses the
id → alias → title order unchanged.

### Classification

`query.parse` trims the raw query, extracts the first complete `"..."` phrase,
and classifies the trimmed text in this order:

| Order | Class | Shape |
| --- | --- | --- |
| 1 | `grammar` | starts with `grammar:` or contains `<-` |
| 2 | `builtin` | starts with `@` |
| 3 | `canonical` | no whitespace and a Zig identifier, dotted path, or `lang:` / `builtin:` prefixed id; a bare keyword/type such as `u8` is not canonical |
| 4 | `code` | contains Zig syntax markers (`[]`, `!void`, `?*`, `->`, `==`, `||`, `...`, ...) or a code keyword/primitive type (`orelse`, `defer`, `usize`, `u32`, `struct`, ...) |
| 5 | `natural_language` | everything else |

Classification only adds a routing boost; it never filters candidates. The
order above is the implemented order (`query.classify`); the canonical shape
explicitly excludes `grammar:` and `@` forms, so it cannot shadow them.

### Tokenization

Queries use the Phase 1 `index.tokenize`, so `ArrayList` and `array_list`
behave consistently. `ArrayList` yields the lowercase subtokens `arraylist`,
`array`, and `list`; the exact-case token is skipped because scoring terms are
lowercase. There is **no stemming** and **no synonym expansion**. A minimal
stopword list (`the`, `a`, `and`, ...) is dropped by the tokenizer; Zig
keywords such as `for` and `orelse` are kept. A quoted phrase is used only for
the phrase bonus; it is also tokenized like the rest of the query.

## BM25F scoring

For a query term `t`, node `d`, and field `f`:

```text
tf'(t,d)   = Σ_f  w_f · tf(t,d,f) / (1 − b + b · len(d,f) / avg_len(f))
idf(t)     = ln(1 + (N − df(t) + 0.5) / (df(t) + 0.5))
score(t,d) = idf(t) · tf'(t,d) / (k1 + tf'(t,d))
score(q,d) = Σ_t score(t,d)
```

- `N` is `index.doc_count`; `df(t)` counts the distinct nodes that carry a
  posting for `t` (a term's postings are node-ordered, so one pass derives it).
- `len(d,f)` is the **raw token count** of field `f` in node `d`; `avg_len(f)`
  is the mean raw field length over all `N` documents, precomputed once in
  `Engine.init` from `index.field_lengths`. Each field is normalized against its
  own average, never against a combined document length.
- A field whose average length is zero is skipped rather than divided by zero.
- One posting carries exactly one field bit; its `matched_fields` mask is ORed
  into the node's mask, which is what `--explain` and `--json` report.
- Duplicate query terms are summed (`score × multiplicity`); coverage counts
  distinct terms and weights them by query class (see below).

Two additions sit on top of the plan's formula. The per-term idf used for
scoring is capped at `max_idf = 4.0`; the exported `idf()` still returns the
uncapped formula above. And in `natural_language` and `code` queries only, the
control-flow words `for`, `while`, `if`, `else`, `switch`, `try`, `catch`,
`defer`, `orelse`, `and`, `or`, `return`, `break`, and `continue` contribute
`prose_keyword_factor` (0.25) of their score, matched weight, and best-term
value; every other term and class keeps full weight. Matches are never dropped.

Final constants (frozen 2026-12-31 14:52; source of truth is
`src/search/score.zig` and the `ranking` block of `src/search/engine.zig`):

| Constant | Value | Effect |
| --- | --- | --- |
| `k1` | `1.2` | BM25 term-frequency saturation |
| `b` | `0.75` | field-length normalization strength |
| `max_idf` | `4.0` | per-term idf cap inside `scoreTerm` (`idf()` itself is uncapped) |
| title weight | `3.0` | `index.weight(.title)` |
| qualified-name weight | `2.5` | `index.weight(.qualified_name)` |
| alias weight | `2.0` | `index.weight(.alias)` |
| summary weight | `1.5` | `index.weight(.summary)` |
| body weight | `1.0` | `index.weight(.body)` |
| code weight | `1.2` | `index.weight(.code)` |
| exact boost | `8.0` | added once to the resolved exact target |
| phrase boost | `1.5 × best term score` | added once when the quoted phrase occurs verbatim |
| grammar routing boost | `10.0` | `grammar` node for a grammar-class query |
| builtin routing boost | `12.0` | node whose id starts `builtin:` for a builtin-class query |
| code routing boost | `1.0` | node whose `code` field contributed a posting for a code-class query |
| coverage boost | `4.0` | full value at full weighted coverage |
| section prior | `4.0` | added to every `section` node for non-family queries |
| concept prior | `8.0` | added to every `concept` node for non-family queries |
| module prior | `5.0` | added to every `module` node for non-family queries |
| depth shallow prior | `3.0` | id with 2 or fewer segments |
| depth mid prior | `1.5` | id with exactly 3 segments |
| depth deep penalty | `2.0` per segment | id with 5+ segments: `−2 × (depth − 4)` |
| title-token boost | `2.0` per match | builtin nodes only: distinct query terms matching a title token |
| title-exact boost | `0.25` | node title equals a query term (case-insensitive, non-family queries) |
| full-coverage symbol boost | `2.0` | symbol matching every scorable query term (non-family queries) |
| quoted-title penalty | `2.0` | symbol whose title contains `"` (test-name noise, non-family queries) |
| prose-keyword factor | `0.25` | control-flow terms in natural-language/code queries |
| default limit / bounds | `10` / `1..50` | `--limit` is clamped, not rejected |
| snippet window | `240` bytes | UTF-8-safe, ellipsis only when clipped |
| expand score | `0.5 × parent score` | appended 1-hop context, never re-ranked |
| expand caps | `4` per parent, `12` total | `--expand` tail bound |
| neighbors depth / output | `1` (max `5`) / `200` | `--depth`, no `--limit` |
| path max-depth | `4` (max `8`) | `--max-depth` |

The total score shown on a hit is the sum of the components printed by
`--explain`:

```text
score = bm25 + routing + exact + phrase + coverage + collapsed
```

`bm25` is the sum over distinct query terms of
`multiplicity × term weight × score(t,d)`. `exact` is `8.0` only for the
resolved target. `collapsed` is the amount by which an owner's score was raised
to the best collapsed example's score: zero for ordinary hits, and equal to the
whole score for an owner synthesized only from its examples (see “Result
assembly and snippets”).

`routing` is additive and class-dependent:

- **Class boost.** Grammar-class queries add `10.0` to `grammar` nodes;
  builtin-class queries add `12.0` to nodes whose id starts `builtin:`; code-
  class queries add `1.0` when the `code` field contributed a posting.
- **Document and depth priors.** For canonical, natural-language, and code
  queries, every candidate also gets the kind prior (`section` 4.0,
  `concept` 8.0, `module` 5.0), the id-depth prior (≤2 segments +3.0, exactly 3
  +1.5, exactly 4 +0.0, 5+ `−2.0` per extra segment), the title-exact boost
  (+0.25 when the node title equals a query term), and — for symbols only —
  `+2.0` when the symbol matched every scorable query term. A symbol whose
  own title contains a double quote (a synthetic test-name list such as
  `std.array_list."growable"`) instead gets a **`−2.0` quoted-title penalty**,
  which keeps identifier noise out of prose results. Grammar and builtin
  queries skip these priors so a same-named language-reference section cannot
  outrank the node family being named.
- **Builtin title-token boost.** A builtin node adds `2.0` for each distinct
  query term that appears as a token of its own title (`@cmpxchgWeak` for
  `cmpxchg weak`). This applies to builtins in any query class.

These priors are query-independent, additive, and never remove a BM25
candidate. They encode the empirical fact that curated sections, concepts, and
shallow module nodes answer prose intent better than the much larger population
of deep internal symbols.

`coverage` is partial and weighted:

```text
coverage = 4.0 · matched_weight / scorable_weight
```

`matched_weight` sums the class-adjusted weights of the distinct query terms
that have a posting for the node; `scorable_weight` sums the weights of the
distinct query terms that exist anywhere in the index. A term the index never
saw (a typo, an absent API name) cannot be matched and does not lower the
denominator. A node matching all scorable terms earns the full `4.0`.

`phrase` is `1.5 × best weighted single-term contribution` when the quoted
phrase occurs verbatim (case-sensitive substring) in the node's title, summary,
or body. `--expand` tail hits are appended after ranking with `0.5 × parent
score` and zero components.

### Ordering

Candidates are sorted by **score descending, then node index ascending**. In
`auto` mode, a resolved exact target is moved to the front even if another
candidate scored higher; the remaining hits keep the deterministic order. The
same artifact and query always produce the same ordered result.

## Result assembly and snippets

1. Exact target resolved (unless `--mode bm25`), then BM25F over every distinct
   term.
2. `--kind` and `--module` filters are applied **before** truncation. `--kind`
   accepts the `graph.NodeKind` names (`section`, `grammar`, `module`, `symbol`,
   `example`, `guidance`, `concept`, `note`, `builtin`, `external`); `--module`
   is a case-sensitive prefix of the canonical node id (`std.`), not of
   `qualified_name` or an alias.
3. Collapse example hits into their owners (unless `--kind` targets `example`);
   sort; in `auto` mode move the exact target to the front; then truncate to
   `--limit` (default 10, clamped to 1–50).
4. Attach a snippet: the earliest case-insensitive occurrence of any query term
   in `summary`, else in `body`; a 240-byte window starting 120 bytes before
   the match, snapped to UTF-8 boundaries, with a single `…` on each clipped
   side. A node with no term match gets an empty snippet. Snippets are plain
   text, never HTML.
5. Optionally (`--expand`) append 1-hop neighbours across `contains`,
   `member_of`, `example_of`, and `references` edges, deduplicated against
   existing hits, at most 4 per parent and 12 total, each at `0.5 × parent
   score`. Expansion never re-ranks the prefix, and it is honoured in
   `--mode exact` too: the exact target stays hit 1, followed by its bounded
   context.

`total` in JSON is the number of **returned** hits after filtering and
truncation, not the number of candidates considered.

Examples are collapsed into their owner for the main `search` list unless the
`--kind` filter explicitly targets `example` (the `examples` command does, so
it disables collapse). The owner's score is raised to the best collapsed
example's score — never lowered — and the surviving hit carries
`example_count` and a representative `example_node` (the highest-ranked
example). The human renderer prints `examples: N` and `representative: ID`
only when `N > 0`; JSON stays frozen and omits these fields. A collapsed group
whose owner fails the active `--kind`/`--module` filter is dropped. Orphan
examples with no `example_of`/`member_of` owner stay ordinary hits, and the
resolved exact target is never collapsed.

## The five commands

### `search`

```console
$ ./zig-out/bin/zighow search "growable array of u32" --limit 3
std.array_list  (module)  score 12.710
  std/array_list.zig:1
  contains -> std.array_list.std
  contains -> std.array_list.debug
  contains -> std.array_list.assert

std.array_hash_map  (module)  score 12.617
  std/array_hash_map.zig:1
  contains -> std.array_hash_map.std
  contains -> std.array_hash_map.debug
  contains -> std.array_hash_map.assert

std.multi_array_list  (module)  score 12.617
  std/multi_array_list.zig:1
  contains -> std.multi_array_list.std
  contains -> std.multi_array_list.builtin
  contains -> std.multi_array_list.assert
```

`std.ArrayList` is rank 4 for this intent query, inside the plan's top-5 bar;
the three module hits above it match the same generic `array`/`list` tokens
with a shallow-id prior. `--explain` appends the score breakdown and matched field names. The human line
prints, in fixed order, `bm25`, `routing`, `exact`, `phrase`, `coverage`, and
`collapsed` (three decimals), then `exact yes|no`, then `matched_fields` as a
comma+space-separated list in `index.Field` wire order. The six components sum
to the displayed `score` for ranked hits; `--expand` tail hits keep every
component at `0` and derive their score from their parent.

```console
$ ./zig-out/bin/zighow search "growable array" --limit 1 --explain
std.ArrayList  (symbol)  score 13.653
  pub fn ArrayList(comptime T: type) type
  std/std.zig:52
  "A contiguous, growable list of items in memory. This is a wrapper around a"
  uses_type -> builtin:type
  returns -> builtin:type
  contains <- std
  explain: bm25 4.653  routing 5.000  exact 0.000  phrase 0.000  coverage 4.000  collapsed 0.000  exact no  matched_fields title, qualified_name, alias, summary, body, code
```

Example hits collapse into their owner; the human line reports the count and
the highest-ranked representative, while JSON omits both:

```console
$ ./zig-out/bin/zighow search "how do I read a file" --limit 1
lang:File-and-Declaration-Discovery  (section)  score 11.934
  Zig places importance on the concept of whether any piece of code is semantically analyzed ; in essence, whether the compiler "looks at" it.
  langref.html:14081
  "Zig places importance on the concept of whether any piece of code is semantically analyzed ; in essence, whether the compiler "looks at" it."
  examples: 1  representative: example:lang:File-and-Declaration-Discovery:747
  documents -> example:lang:File-and-Declaration-Discovery:747
  contains <- lang:Compilation-Model
  example_of <- example:lang:File-and-Declaration-Discovery:747
```

`--color` is opt-in and is always suppressed for `--json` or when `NO_COLOR`
is set; colour is never inferred from the terminal.

### `explain`

Shows everything known about one node: title, signature (when the node has
one), summary, source, aliases, members, examples, docs, and guidance.

```console
$ ./zig-out/bin/zighow explain lang:Optionals
lang:Optionals  (section)
  title: Optionals
  summary: One area that Zig provides safety without compromising efficiency or readability is with the optional type. The question mark symbolizes the optional type.
  langref.html:7882
  members: lang:Optional-Type lang:null lang:Optional-Pointers
  examples: example:lang:Optionals:377 example:lang:Optionals:378 example:lang:Optionals:379 example:lang:Optionals:380 example:lang:Optionals:381
  docs: example:lang:Optionals:377 example:lang:Optionals:378 example:lang:Optionals:379 example:lang:Optionals:380 example:lang:Optionals:381
  guidance: guidance:Optionals:0 guidance:Optionals:1 guidance:Optionals:2
```

The argument accepts an id, an alias, or an exact title. An unknown node prints
`zighow: explain: unknown node '...'` and exits `1`.

### `neighbors`

Walks the graph in both directions with BFS and prints one entry per
neighbouring node: depth, direction, edge kind, node id, edge weight, and
evidence.

```console
$ ./zig-out/bin/zighow neighbors std.ArrayList --depth 1
neighbors of std.ArrayList (140)
  depth 1  incoming  contains  std  weight 1.000  module-membership
  depth 1  incoming  references  std.Build.ArrayList  weight 1.000  std.ArrayList
  depth 1  incoming  references  std.Build.Module.ArrayList  weight 1.000  std.ArrayList
  ... (137 more)
```

Order is deterministic: `(depth, edge-kind wire order, node index, outgoing
before incoming)`. `--edge` accepts `graph.EdgeKind` names; `--depth` is 1–5
(default 1). Output is capped at 200 neighbours.

### `path`

Shortest path over the same bidirectional BFS order.

```console
$ ./zig-out/bin/zighow path std.ArrayList builtin:type
std.ArrayList -> builtin:type (1 hops)
  std.ArrayList -[uses_type]-> builtin:type
```

`--max-depth` is 1–8 (default 4). If no path exists within the depth, the
command prints `no path from ... to ... within N hops` and exits `0`.

### `examples`

Searches only `kind = example` nodes and uses the same human/JSON shape as
`search`.

```console
$ ./zig-out/bin/zighow examples "read a file" --limit 2
example:lang:Freestanding:775  (example)  score 5.401
  langref.html:14675
  "const fs = require('fs'); const source = fs.readFileSync("./math.wasm"); ..."
  example_of -> lang:Freestanding
  documents <- lang:Freestanding

example:lang:Examples:785  (example)  score 4.450
  langref.html:14906
  "const  namespace_name = @import ( "dir_name/file_name.zig" ); ..."
  example_of -> lang:Examples
  documents <- lang:Examples
```

Long snippets above are shortened with `…` for readability; the real output
prints the full 240-byte window.

## JSON output

`--json` writes exactly one JSON object plus a trailing newline. Keys are
stable; `score` values and hit ordering are deterministic for a given artifact
and query.

### `search --json` and `examples --json`

```json
{
  "query": "growable array",
  "class": "natural_language",
  "mode": "auto",
  "total": 1,
  "hits": [
    {
      "id": "std.ArrayList",
      "kind": "symbol",
      "title": "ArrayList",
      "score": 13.653160095214844,
      "exact": false,
      "matched_fields": ["title", "qualified_name", "alias", "summary", "body", "code"],
      "source": { "path": "std/std.zig", "line": 52, "url": null },
      "snippet": "A contiguous, growable list of items in memory. This is a wrapper around a",
      "aliases": ["std.ArrayListUnmanaged"]
    }
  ]
}
```

- `class` is one of `canonical`, `grammar`, `builtin`, `code`,
  `natural_language`.
- `mode` echoes the requested mode (`auto` for `examples`).
- `matched_fields` names follow `index.Field` wire order: `title`,
  `qualified_name`, `alias`, `summary`, `body`, `code`.
- `source.url` is `null` for stdlib source and a documentation URL for language
  reference nodes.
- `aliases` are the node's alias strings.
- JSON is frozen across the example-collapse change: it has no
  `example_count`, `example_node`, or score-component fields, and `total`
  counts surviving owners after collapse and truncation.
- `examples --json` uses this same envelope with `hits[].kind = "example"`.

### `explain --json`

```json
{
  "id": "lang:Optionals",
  "kind": "section",
  "title": "Optionals",
  "signature": null,
  "summary": "One area that Zig provides safety without compromising efficiency or readability is with the optional type.\nThe question mark symbolizes the optional type.",
  "source": { "path": "langref.html", "line": 7882, "url": "https://ziglang.org/documentation/0.17.1/" },
  "aliases": [],
  "members": ["lang:Optional-Type", "lang:null", "lang:Optional-Pointers"],
  "examples": ["example:lang:Optionals:377", "example:lang:Optionals:378", "example:lang:Optionals:379", "example:lang:Optionals:380", "example:lang:Optionals:381"],
  "docs": ["example:lang:Optionals:377", "example:lang:Optionals:378", "example:lang:Optionals:379", "example:lang:Optionals:380", "example:lang:Optionals:381"],
  "guidance": ["guidance:Optionals:0", "guidance:Optionals:1", "guidance:Optionals:2"]
}
```

`members`, `examples`, `docs`, and `guidance` are node-id strings. `aliases`
are alias strings (the same strings as `search --json`). `docs` and `examples`
happen to be the same node list for this section; they are independent edges in
the graph.

### `neighbors --json`

```json
{
  "id": "std.ArrayList",
  "neighbors": [
    {
      "id": "std",
      "kind": "contains",
      "depth": 1,
      "direction": "incoming",
      "weight": 1,
      "evidence": "module-membership"
    }
  ]
}
```

`direction` is `"outgoing"` or `"incoming"`. `evidence` is the edge evidence
string from the artifact.

### `path --json`

```json
{
  "from": "std.ArrayList",
  "to": "builtin:type",
  "found": true,
  "hops": [
    { "from": "std.ArrayList", "to": "builtin:type", "kind": "uses_type" }
  ]
}
```

When no path is found, the envelope is still valid:
`{"from":...,"to":...,"found":false,"hops":[]}`.

## Exit codes

| Code | Meaning |
| --- | --- |
| `0` | success, including an empty result set (`no results`) and a not-found path |
| `1` | unreadable or invalid/corrupt artifact; unknown node for `explain`, `neighbors`, or `path` |
| `2` | usage error: missing/unknown command, missing required argument, unknown option, invalid `--kind`/`--edge`/`--mode`, non-numeric or out-of-range `--limit`/`--depth`/`--max-depth` |

`--limit` values above 50 are clamped to 50 (not an error) and `0` is clamped
to 1; a negative or non-numeric `--limit` is a usage error. `--depth` outside
1–5 and `--max-depth` outside 1–8 are usage errors.

## Performance

Measured on the pinned artifact (36,556,471 bytes; 72,810 nodes) with the
final frozen `ReleaseSafe` build (2026-12-31 14:52) on Apple silicon. An earlier
series ran while the host was busy with parallel builds (load average ≈ 9), so
wall times varied; CPU times were stable and are reported alongside.

| Measurement | Result |
| --- | --- |
| Process start only (`zighow --help`, 20 runs) | 0.13 s total → **~6.5 ms per run** |
| One-shot `search "growable array"` (5 runs: 0.21, 0.19, 0.20, 0.19, 0.20 s) | **median wall 0.20 s**; user CPU ~0.16 s. An earlier quieter series measured median 0.17 s (user 0.15 s); under shared build load it reached 0.36 s (user 0.18 s). |
| `inspect` (read + validate + decode + counts, 3 runs) | median **~0.22 s** |
| Warm query inside one process (eval harness, 1-case vs 640-case runs) | (1.01−0.23)/639 ≈ **1.22 ms**, (0.99−0.21)/639 ≈ 1.22 ms → **median ≈ 1.2 ms per query**. A quieter session measured **0.47 ms**; query-shape variation stayed between ~0.3 ms and ~1.7 ms. |

Interpretation:

- The stated target `decode ≤ 500 ms` is met: a complete one-shot `search`
  (read 36.5 MB, validate, decode, score, print) is well under 0.5 s even under
  load.
- A CLI invocation cannot separate decode from search: every process decodes
  the artifact again, so the ~0.17–0.36 s one-shot number is dominated by decode
  and I/O, not by ranking. The warm-query number above comes from timing the
  existing `zighow-eval` harness with 1 and 640 identical cases in the **same**
  process and dividing the difference by 639, which isolates per-query work
  after decode. It is comfortably below the `warm query ≤ 50 ms` target.
- Do not read the one-shot wall time as "query latency": it is process start +
  decode + one query.

No source was modified to instrument these numbers.

## Determinism and the offline guarantee

- The same artifact and the same query produce identical JSON and identical
  human ordering. Sorting is explicit `(score desc, node index asc)`; hash maps
  are used only for lookup, never to emit order.
- `neighbors`, `path`, `explain`, and `examples` use deterministic BFS order,
  deduplication, and index-sorted lists.
- Search reads only the artifact. It opens no socket and never touches
  `vendor/`; `tests/offline.sh` covers the binary's network and file behaviour.
- `tests/search-eval.sh` is the CLI-level regression gate against the real
  artifact. `make eval` runs the 60-case golden set and fails below 60% top-1 or
  85% top-5; the current measured rates are below both gates (see “Ranking
  quality on the golden set”).

## Ranking quality on the golden set

`make eval` runs `tests/search-golden.tsv` (60 rows) through `zighow-eval`.
Frozen result at the final constant set (2026-12-31 14:52):

| Metric | Result | Gate |
| --- | --- | --- |
| cases | 60 | — |
| top-1 | **34/60 (56.7%)** | ≥60% — **FAIL** |
| top-5 | **47/60 (78.3%)** | ≥85% — **FAIL** |
| unresolved expected ids | 0 | 0 — pass |
| verdict | **FAIL** | — |

The plan's 60%/85% quality bar is **not met** by this build; do not present it
as met. The full change-by-change evidence, the 13 remaining misses, and the
reverted experiments are in
[`.superpowers/sdd/2026-12-31-zighow-phase2/tuning-report.md`](.superpowers/sdd/2026-12-31-zighow-phase2/tuning-report.md).
The golden-set revision (four lexically unreachable rows moved to an appendix,
plus the reason each is unreachable) is in
[`golden-report.md`](.superpowers/sdd/2026-12-31-zighow-phase2/golden-report.md#appendix--lexically-unreachable-excluded-from-the-acceptance-denominator).

Why the remaining misses are a documented lexical ceiling, not a search bug:
the expected symbol and the query often share only one generic token
(`string`, `file`, `list`, `command`), while a shallow doc or module node
matches two or more of the query's words. With no stemming and no synonyms —
both explicitly out of scope — BM25F cannot prefer the symbol on meaning alone.
Examples from the tuning report: `format into an allocated string` (expected
`std.fmt.allocPrint`, rank 33), `read command line arguments`
(`std.process.Args`, rank 47), `sort a list of integers` (`std.sort.block`,
rank 7). Pushing these higher needs query expansion or synonym data, which
Phase 2 excludes.

The plan's canonical intent query is still inside its top-5 bar:
`search "growable array of u32"` returns `std.ArrayList` at rank 4, and exact
`search std.ArrayList` is hit 1 (`tests/search-eval.sh` asserts both the
top-5 intent case and the exact hit).

## Limitations

- **No embeddings, vectors, model inference, or LLM calls.** Ranking is
  lexical BM25F plus explicit boosts.
- **Golden-set quality is below the plan's gate.** 34/60 top-1 and 47/60 top-5
  on the frozen 60-row set; the remaining misses are the documented lexical
  ceiling (generic shared tokens), not recoverable without stemming or
  synonyms.
- **No corpus re-read.** Only the artifact is queried; if the corpus changes,
  rebuild the artifact with `make graph`.
- **No synonyms and no stemming.** `arrays` does not match `array` by
  stemming; only the tokenizer's lowercase subtokens and exact postings are
  used. A completely different word with the same meaning will not match.
- **Phase 1 diagnostics are not ranking signals.** The artifact records 608
  build diagnostics (duplicate ids, export-alias collisions) and 20,293
  unresolved references; those counts are never used to boost, filter, or
  penalize a hit.
- **Alias collisions.** Some exported names are aliases rather than distinct
  nodes. The artifact reports, for example, that `std.ArrayListUnmanaged`
  resolves to `std.ArrayList`, so `explain std.ArrayListUnmanaged` and
  `path std.ArrayList std.ArrayListUnmanaged` operate on `std.ArrayList`
  (the latter is a 0-hop path). Exact lookup only finds names present as ids,
  aliases, or exact titles.
- **Titles are not unique.** Exact title resolution is a case-sensitive linear
  scan and returns the first matching node in insertion order.
- **No typo tolerance.** A misspelled identifier falls through to BM25F
  subtokens, not fuzzy edit-distance matching.
- **Phrase matching is a verbatim substring check** over stored title, summary,
  and body — not positional phrase search over the index.
- **`neighbors` has no `--limit`**; it prints at most 200 neighbours. `--depth`
  is capped at 5 and `path --max-depth` at 8 to keep one invocation
  interactive.
- **JSON schema is stable but scores are not a contract.** Treat `score` as a
  relative ordering signal for one artifact; do not compare absolute values
  across artifacts or builds.
- **`--explain` only affects human `search` output.** `explain` is a separate
  node view; `search --json` has no score-component fields.

## Known deviations from the Phase 2 plan prose

These are documented so callers are not surprised; they are implementation
facts, not promises for a future release.

1. The frozen interface notes describe `Explanation.aliases` as node indices;
   the CLI renders the node's alias strings instead (human and JSON), which is
   what a caller can actually resolve with `explain`.
2. `path FROM TO` with both arguments resolving to the same node returns a
   0-hop path (`FROM -> TO (0 hops)`) rather than a one-hop edge search.
3. Routing classification checks `grammar`/`builtin` before the canonical shape
   (the plan lists canonical first). Canonical shape explicitly excludes both,
   so the observable classes match the plan.
