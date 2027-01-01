#!/usr/bin/env bash
# search-eval.sh — Phase 2 search regression gate against the real artifact.
#
# Runs the shipped CLI (not the unit tests) against
# `.zig-cache/knowledge.zhg` and asserts the behaviours the Phase 2 plan
# promises:
#
#   1. exact `std.ArrayList` is hit 1;
#   2. "growable array" has `std.ArrayList` in the top 5;
#   3. `neighbors std.ArrayList` is non-empty;
#   4. `explain lang:Optionals` includes the `langref.html` source;
#   5. `search --json` parses, has a consistent `total`, contains
#      `std.ArrayList` in its hits (the plan's top-5 bar, not top-1), and every
#      hit carries a non-null `source.path`.
#
# The artifact is expensive to build and is shared with the tuning workflow, so
# this script never rebuilds it: it builds the binary only when it is missing,
# then fails with a clear message if the artifact is absent.
# It also never rebuilds an existing binary: after changing `src/search`, run
# `make build` (or remove `zig-out/bin/zighow`) so these checks exercise fresh
# code.
#
# Usage: bash tests/search-eval.sh   (or `make search-eval`)
# Environment: ZIG (default: zig on PATH), ARTIFACT (default:
# .zig-cache/knowledge.zhg).
set -euo pipefail

repo_root="$(CDPATH="" cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd -- "$repo_root"

bin="$repo_root/zig-out/bin/zighow"
artifact="${ARTIFACT:-$repo_root/.zig-cache/knowledge.zhg}"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

if [ ! -x "$bin" ]; then
    ZIG="${ZIG:-zig}"
    if ! command -v "$ZIG" >/dev/null 2>&1; then
        echo "FAIL: '$ZIG' not found; install Zig 0.17.1 or set ZIG=/path/to/zig" >&2
        exit 1
    fi
    echo "== search-eval: binary missing; building with '$ZIG' =="
    "$ZIG" build -Doptimize=ReleaseSafe || fail "zig build failed"
fi

if [ ! -f "$artifact" ]; then
    fail "artifact missing: $artifact (run 'make graph' or set ARTIFACT=/path/to/knowledge.zhg)"
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/zighow-search-eval.XXXXXX")"
trap 'rm -rf "$work"' EXIT

echo "== search-eval: exact identifier ranks first =="
if ! "$bin" search std.ArrayList --artifact "$artifact" >"$work/exact.txt"; then
    fail "search std.ArrayList exited non-zero"
fi
first_id="$(awk 'NR == 1 { print $1; exit }' "$work/exact.txt")"
if [ "$first_id" != "std.ArrayList" ]; then
    fail "search std.ArrayList: hit 1 is '$first_id', expected 'std.ArrayList'"
fi
echo "PASS: std.ArrayList is hit 1"

echo "== search-eval: intent query reaches the top 5 =="
if ! "$bin" search "growable array" --artifact "$artifact" >"$work/growable.txt"; then
    fail "search 'growable array' exited non-zero"
fi
awk '/^[^[:space:]]/ { print $1; n++; if (n == 5) exit }' \
    "$work/growable.txt" >"$work/growable-top5.txt"
if ! grep -qx 'std.ArrayList' "$work/growable-top5.txt"; then
    echo "--- top 5 for 'growable array' ---" >&2
    cat "$work/growable-top5.txt" >&2
    fail "search 'growable array': std.ArrayList is not in the top 5"
fi
echo "PASS: 'growable array' has std.ArrayList in the top 5"

echo "== search-eval: neighbors are non-empty =="
if ! "$bin" neighbors std.ArrayList --artifact "$artifact" >"$work/neighbors.txt"; then
    fail "neighbors std.ArrayList exited non-zero"
fi
if ! grep -q '^neighbors of std.ArrayList (' "$work/neighbors.txt"; then
    fail "neighbors std.ArrayList: missing the 'neighbors of ...' header"
fi
neighbor_count="$(awk '/^  depth / { n += 1 } END { print n + 0 }' "$work/neighbors.txt")"
if [ "$neighbor_count" -eq 0 ]; then
    fail "neighbors std.ArrayList returned no neighbours"
fi
echo "PASS: neighbors std.ArrayList returned $neighbor_count neighbours"

echo "== search-eval: explain carries the language-reference source =="
if ! "$bin" explain lang:Optionals --artifact "$artifact" >"$work/explain.txt"; then
    fail "explain lang:Optionals exited non-zero"
fi
if ! grep -q '^lang:Optionals  (section)' "$work/explain.txt"; then
    fail "explain lang:Optionals: missing the 'lang:Optionals' header"
fi
if ! grep -q 'langref.html' "$work/explain.txt"; then
    fail "explain lang:Optionals: source does not mention langref.html"
fi
echo "PASS: explain lang:Optionals cites langref.html"

echo "== search-eval: JSON parses and cites a source =="
if ! "$bin" search "growable array" --json --artifact "$artifact" >"$work/search.json"; then
    fail "search --json exited non-zero"
fi
if command -v python3 >/dev/null 2>&1; then
    python3 - "$work/search.json" <<'PY' || fail "search --json did not parse or lacked a source citation"
import json
import sys

with open(sys.argv[1], "r", encoding="utf-8") as handle:
    payload = json.load(handle)

assert payload["query"] == "growable array", "unexpected query echo"
assert payload["class"] == "natural_language", "unexpected query class"
assert payload["total"] == len(payload["hits"]), "total does not match hits"
assert payload["hits"], "no hits"
assert any(hit["id"] == "std.ArrayList" for hit in payload["hits"]), (
    "std.ArrayList is not among the returned hits"
)
for hit in payload["hits"]:
    assert hit.get("matched_fields"), "hit %r has no matched_fields" % hit.get("id")
    source = hit.get("source") or {}
    assert source.get("path"), "hit %r has no source.path citation" % hit.get("id")
PY
else
    grep -q '"hits":\[' "$work/search.json" ||
        fail "search --json: no hits array (and python3 is unavailable for a full parse)"
    grep -q '"id":"std.ArrayList"' "$work/search.json" ||
        fail "search --json: std.ArrayList is not among the hits"
    grep -q '"source":{"path":"[^"]' "$work/search.json" ||
        fail "search --json: no source citation found (and python3 is unavailable for a full parse)"
fi
echo "PASS: search --json parses, contains std.ArrayList, and cites sources"

echo "PASS: search regression checks passed"
