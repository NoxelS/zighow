#!/usr/bin/env bash
# determinism.sh — the byte-identical-output guarantee, end to end.
#
# Builds the binary from the current sources, runs `zighow build` twice
# against the same vendored corpus into two distinct output paths, and
# compares SHA-256 digests of both `.zhg` artifacts and both JSON companion
# reports (counts and diagnostics included). Any difference is a failure:
# two runs of the same corpus and builder must be indistinguishable.
#
# Usage: bash tests/determinism.sh   (or via `make verify`)
# Environment: ZIG (default: zig on PATH)
set -euo pipefail

repo_root="$(CDPATH="" cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd -- "$repo_root"

ZIG="${ZIG:-zig}"
if ! command -v "$ZIG" >/dev/null 2>&1; then
    echo "FAIL: '$ZIG' not found; install Zig 0.17.1 or set ZIG=/path/to/zig" >&2
    exit 1
fi

corpus="vendor/zig-0.17.1"
for f in manifest.json langref.html sources.tar; do
    if [ ! -f "$corpus/$f" ]; then
        echo "FAIL: vendored corpus file missing: $corpus/$f" >&2
        exit 1
    fi
done

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

echo "== determinism: building binary from current sources =="
"$ZIG" build -Doptimize=ReleaseSafe
bin="$repo_root/zig-out/bin/zighow"

work="$(mktemp -d "${TMPDIR:-/tmp}/zighow-determinism.XXXXXX")"
trap 'rm -rf "$work"' EXIT

echo "== determinism: build #1 =="
"$bin" build --corpus "$corpus" --out "$work/a/knowledge.zhg" --json-report
echo "== determinism: build #2 =="
"$bin" build --corpus "$corpus" --out "$work/b/knowledge.zhg" --json-report

fail=0

hash_a="$(sha256_of "$work/a/knowledge.zhg")"
hash_b="$(sha256_of "$work/b/knowledge.zhg")"
echo "artifact #1 SHA-256: $hash_a"
echo "artifact #2 SHA-256: $hash_b"
if [ "$hash_a" != "$hash_b" ]; then
    echo "FAIL: the two artifacts differ; the build is not deterministic" >&2
    fail=1
fi

report_a="$(sha256_of "$work/a/knowledge.json")"
report_b="$(sha256_of "$work/b/knowledge.json")"
echo "report   #1 SHA-256: $report_a"
echo "report   #2 SHA-256: $report_b"
if [ "$report_a" != "$report_b" ]; then
    echo "FAIL: the two JSON reports differ; diagnostics or counts are not deterministic" >&2
    fail=1
fi

if [ "$fail" -ne 0 ]; then
    exit 1
fi
echo "PASS: both builds produced byte-identical artifacts and reports"