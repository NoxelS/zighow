# The ZHG1 format

This document specifies the `ZHG1` knowledge-graph artifact written by
`zighow build` (file extension `.zhg`). It is implementation documentation
for readers and writers of the artifact — Phase 2 queries it, and any future
tooling that consumes it. The authoritative implementation is
[`src/zhg.zig`](src/zhg.zig); this document mirrors it and must be updated in
the same change as any wire-format edit.

Format version: **1**. Corpus version: **0.17.1**.

## General rules

- **Byte order.** Every integer and float is little-endian, fixed-width.
  There is no variable-length encoding anywhere in the payload.
- **Strings.** Every distinct string is stored exactly once, length-prefixed,
  in the `strings` section (id 1). All other sections reference strings by a
  4-byte (u32) index into that table. The table is built in a fixed
  traversal order (nodes, edges, index, grammar, metadata), never from
  hash-map iteration, so identical graphs always produce identical bytes.
- **Absent strings.** The index `0xFFFF_FFFF` (`no_string`) marks an absent
  optional field.
- **Counts.** All record counts are u32. The reader bounds-checks every count
  against the remaining bytes of its section before allocating anything.
- **Enums.** Node and edge kinds are written with their `enum(u8)` tag. The
  reader rejects tags outside the declared vocabularies below. Tag order is
  part of the wire contract and must not be reordered.
- **Determinism.** No timestamps, absolute paths, hostnames, or environment
  values enter the payload. Two builds of the same corpus with the same
  builder produce byte-identical artifacts (verified by
  `tests/determinism.sh`).

## File layout

```text
header    "ZHG1" | format_version u16 | flags u32 | section_count u32 |
          corpus_version_len u16 | corpus_version bytes
directory section_count × { id u16 | offset u64 | size u64 }
          ids ascend from 1; offsets are absolute; sections follow the
          directory and never overlap
sections  strings, nodes, edges, adjacency, index, grammar, metadata
footer    payload_len u64 | SHA-256 of all preceding bytes
```

### Header (14 fixed bytes + corpus version)

| Field | Type | Value |
| --- | --- | --- |
| magic | 4 bytes | `ZHG1` |
| format_version | u16 | `1` — the only version this build reads and writes |
| flags | u32 | `0` — reserved; nothing is set in Phase 1 |
| section_count | u32 | `7` — any other value is `BadSection` |
| corpus_version_len | u16 | length of the corpus version string |
| corpus_version | bytes | `0.17.1`, recorded verbatim from the corpus manifest |

### Section directory

Seven entries of 18 bytes each: `id u16 | offset u64 | size u64`. Offsets are
absolute positions in the file. The reader rejects ids out of order, sections
placed before the directory end, overlapping sections, and sections past the
end of the payload.

| id | section | contents |
| --- | --- | --- |
| 1 | strings | the string table |
| 2 | nodes | every graph node |
| 3 | edges | every graph edge, canonically sorted |
| 4 | adjacency | outgoing and incoming CSR adjacency lists |
| 5 | index | BM25-ready inverted index |
| 6 | grammar | language-reference grammar productions |
| 7 | metadata | corpus manifest, build stats, diagnostics |

### Footer (40 bytes)

| Field | Type | Meaning |
| --- | --- | --- |
| payload_len | u64 | byte length of everything before the footer |
| digest | 32 bytes | SHA-256 of the checksum region |

**Checksum region.** The SHA-256 digest covers every byte before itself:
header, directory, all seven section bodies, and the `payload_len` field.
The reader anchors the footer to the end of the file, requires the stored
length to match the file exactly, and rejects any payload whose digest does
not cover it unchanged (`ChecksumMismatch`).

## Integer widths

| Width | Used for |
| --- | --- |
| u8 | node kind tag, edge kind tag, posting `field_mask` |
| u16 | format_version, section-directory entry id, corpus_version_len |
| u32 | flags, section_count, every record count, every string-table index (including `no_string`), node/edge id endpoints, `source_line`, CSR offsets, postings' node id and `tf`, file counts, per-kind counts, issue counts |
| u64 | section offset and size, footer `payload_len`, corpus file `bytes`, `std_bytes`, every build stat |
| f32 | edge `weight`, index `avg_length`, doc and field lengths, token frequency normalizations |

## Section layouts

Counts are u32; `idx` means a u32 string-table index; `?` fields carry
`no_string` when absent.

### 1. strings

`count`, then per string `{ len u32 | bytes }` in first-use traversal order.

### 2. nodes

`count`, then per node:

| Field | Type |
| --- | --- |
| id | idx (the canonical symbol id, e.g. `std.array_list.ArrayList.append`) |
| kind | u8 NodeKind tag |
| title | idx |
| qualified_name | idx or `no_string` |
| summary | idx or `no_string` |
| body | idx or `no_string` |
| signature_text | idx or `no_string` |
| source_url | idx or `no_string` |
| source_path | idx or `no_string` |
| source_line | u32 or `no_string` |
| provenance | idx or `no_string` |
| alias_count | u32 |
| aliases | alias_count × idx (exported alias paths; unique across the graph) |

Node kinds (tag order is the wire contract):

| tag | kind | tag | kind |
| --- | --- | --- | --- |
| 0 | section | 5 | guidance |
| 1 | grammar | 6 | concept |
| 2 | module | 7 | note |
| 3 | symbol | 8 | builtin |
| 4 | example | 9 | external |

### 3. edges

`count`, then per edge:

| Field | Type |
| --- | --- |
| src | u32 node id |
| dst | u32 node id |
| kind | u8 EdgeKind tag |
| weight | f32 |
| evidence | idx |

Edges are stored in canonical `(src, kind, dst, evidence)` order. Every edge
target exists; unresolved references never become edges (they are counted in
the metadata stats instead).

Edge kinds (tag order is the wire contract):

| tag | kind | tag | kind |
| --- | --- | --- | --- |
| 0 | contains | 9 | grammar_example |
| 1 | documents | 10 | concept_map |
| 2 | references | 11 | alternative_to |
| 3 | calls | 12 | prefer_over |
| 4 | uses_type | 13 | requires |
| 5 | returns | 14 | warns |
| 6 | member_of | 15 | see_also |
| 7 | example_of | 16 | guidance_for |
| 8 | grammar_ref | 17 | curated_for |

### 4. adjacency

Derived from the same sorted edge order, so it adds no new ordering freedom:

```text
node_count u32
outgoing CSR: offsets (node_count + 1) × u32 | edge_count × u32 (edge index)
incoming CSR: offsets (node_count + 1) × u32 | edge_count × u32 (edge index)
```

Outgoing lists follow `(src, kind, dst, evidence)` order per node; incoming
lists follow the same global order restricted to the target node.

### 5. index

BM25-ready postings, deterministic by construction: nodes are indexed in id
order, terms are sorted lexicographically, and same-node postings follow the
field wire order.

| Field | Type |
| --- | --- |
| doc_count | u32 |
| avg_length | f32 |
| doc_lengths | doc_count × f32 |
| field_lengths | doc_count × 6 × f32 (per field, wire order) |
| term_count | u32 |
| per term | term idx | posting_count u32 | postings |
| per posting | node u32 | field_mask u8 | tf u32 |

`field_mask` carries exactly one field bit. Bit order is the wire contract
and must not be reordered:

| bit | field | BM25 weight |
| --- | --- | --- |
| 1 | title | 3.0 |
| 2 | qualified_name | 2.5 |
| 4 | alias | 2.0 |
| 8 | summary | 1.5 |
| 16 | body | 1.0 |
| 32 | code | 1.2 |

`tf` counts the term's occurrences within that field only, so Phase 2 can
normalize per field and apply the weights above in its score.

### 6. grammar

`count`, then per production:

| Field | Type |
| --- | --- |
| name | idx |
| text | idx |
| ref_count | u32 |
| refs | ref_count × idx |

### 7. metadata

```text
manifest:
  version idx
  file_count u32
  per file: path idx | url idx | bytes u64 | sha256 idx
  counts:
    headings u32 | pre_blocks u32 | grammar_rules u32
    std_files u32 | std_bytes u64
    ast_candidates u32 | ast_roots u32
    by_kind_count u32 | per kind: kind idx | count u32
stats:
  nodes u64 | edges u64 | declarations u64
  examples u64 | exclusions u64 | unresolved u64
diagnostics:
  issue_count u32 | per issue: node_id idx | message idx
```

The manifest carries the corpus pins (`manifest.json` hashes and byte counts)
so a consumer can verify which corpus produced the artifact. `diagnostics`
carries the non-fatal graph issues found during validation; `unresolved` in
`stats` counts references that could not be resolved to a node.

## Validation and versioning

The reader (`zhg.decode`) validates, in order: magic, format version,
directory structure, footer checksum, then every count against the remaining
bytes and every index/tag range — before exposing any data. Failures are
`BadMagic`, `UnsupportedVersion`, `Truncated`, `BadSection`,
`ChecksumMismatch`, `InvalidData`, or `Overflow`.

**Versioning policy.**

- `format_version` is a u16. This build reads and writes exactly `1`; any
  other value is rejected with `UnsupportedVersion`.
- Adding a new optional section or a new enum tag at the end of a vocabulary
  is a compatible extension: readers keyed on the directory can skip unknown
  section ids, and unknown tags should be treated as data, not corruption.
  Any such change bumps `format_version` to `2` only when it changes the
  meaning of existing bytes.
- Any change to field order, widths, or byte order is breaking: it gets a
  new magic string (`ZHG2`, ...), never a silent reinterpretation of `ZHG1`.
- The `flags` field is reserved; Phase 1 writes `0`. Readers must ignore
  unknown flag bits rather than reject them.