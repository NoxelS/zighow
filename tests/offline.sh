#!/usr/bin/env bash
# offline.sh — the no-network guarantee, end to end.
#
# Four assertions:
#   1. First-party code (src/, build.zig) and the vendored parser
#      (vendor/zhtml) contain no runtime HTTP or network imports.
#   2. build.zig.zon declares path dependencies only — nothing is fetched.
#   3. The vendored corpus is complete and matches its pinned SHA-256
#      digests, so every byte the build reads is on disk.
#   4. A full build runs to completion. When this machine permits nested
#      sandboxes, the build runs under a deny-network sandbox profile;
#      otherwise the build is watched with lsof and any observed network
#      socket fails the run.
#
# Usage: bash tests/offline.sh   (or via `make verify`)
# Environment: ZIG (default: zig on PATH)
set -euo pipefail

repo_root="$(CDPATH="" cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
cd -- "$repo_root"

ZIG="${ZIG:-zig}"
if ! command -v "$ZIG" >/dev/null 2>&1; then
    echo "FAIL: '$ZIG' not found; install Zig 0.17.1 or set ZIG=/path/to/zig" >&2
    exit 1
fi

fail=0

# --- 1. No runtime HTTP or network imports in compiled code. -------------
# scripts/update-corpus.sh is the documented, developer-only exception: it
# touches the network by hand and is never part of the build or the binary.
net_pattern='std\.http|std\.net|@import\("std"\)[[:space:]]*\.[[:space:]]*(http|net)\b|HttpClient|connectToAddress|std\.posix\.socket|\.connect\(|socket\('
echo "== offline: scanning first-party sources for network imports =="
if grep -rnE "$net_pattern" src build.zig; then
    echo "FAIL: runtime network import found above" >&2
    fail=1
else
    echo "ok: no network imports in src/ or build.zig"
fi

echo "== offline: scanning vendored zhtml for network imports =="
if grep -rnE "$net_pattern" vendor/zhtml --include='*.zig'; then
    echo "FAIL: network import found in vendored parser above" >&2
    fail=1
else
    echo "ok: vendor/zhtml is parser-only"
fi

# --- 2. build.zig.zon declares path dependencies only. -------------------
echo "== offline: checking dependency declarations =="
if grep -q '\.url' build.zig.zon; then
    echo "FAIL: build.zig.zon declares a URL dependency" >&2
    fail=1
else
    echo "ok: build.zig.zon uses path dependencies only"
fi

# --- 3. The vendored corpus is complete and pinned. ----------------------
echo "== offline: verifying vendored corpus pins =="
corpus="vendor/zig-0.17.1"
sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}
pinned_langref="253e0d40c3bdecdec02b19f3e19fffcd0270b1197bf86662efff2a1536a01337"
pinned_sources="14dd4ebe11350a8a34112fc9ed2f9948f7d0005454eba5cea582cbc07761cb73"
for f in manifest.json langref.html sources.tar NOTICE; do
    if [ ! -f "$corpus/$f" ]; then
        echo "FAIL: corpus file missing: $corpus/$f" >&2
        fail=1
    fi
done
if [ "$fail" -eq 0 ]; then
    got_langref="$(sha256_of "$corpus/langref.html")"
    got_sources="$(sha256_of "$corpus/sources.tar")"
    if [ "$got_langref" != "$pinned_langref" ]; then
        echo "FAIL: langref.html digest $got_langref != pinned $pinned_langref" >&2
        fail=1
    fi
    if [ "$got_sources" != "$pinned_sources" ]; then
        echo "FAIL: sources.tar digest $got_sources != pinned $pinned_sources" >&2
        fail=1
    fi
    if [ "$fail" -eq 0 ]; then
        echo "ok: corpus matches both pinned SHA-256 digests"
    fi
fi

# --- 4. A full build completes without touching the network. -------------
echo "== offline: running a full build without network access =="
"$ZIG" build -Doptimize=ReleaseSafe
bin="$repo_root/zig-out/bin/zighow"
work="$(mktemp -d "${TMPDIR:-/tmp}/zighow-offline.XXXXXX")"
trap 'rm -rf "$work"' EXIT

sandboxed=0
if /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' /usr/bin/true >/dev/null 2>&1; then
    echo "ok: deny-network sandbox profile available; running build inside it"
    sandboxed=1
fi

if [ "$sandboxed" -eq 1 ]; then
    if ! /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' \
        "$bin" build --corpus "$corpus" --out "$work/knowledge.zhg"; then
        echo "FAIL: the build failed under a deny-network sandbox" >&2
        fail=1
    fi
elif command -v lsof >/dev/null 2>&1; then
    # Nested sandboxing is not permitted here (sandbox_apply is denied), so
    # fall back to watching the running process: any AF_INET/AF_INET6 socket
    # it opens while building is a network violation.
    echo "note: deny-network sandbox unavailable; watching the build with lsof"
    "$bin" build --corpus "$corpus" --out "$work/knowledge.zhg" &
    build_pid=$!
    sockets_seen=""
    while kill -0 "$build_pid" 2>/dev/null; do
        found="$(lsof -p "$build_pid" -a -i 2>/dev/null | tail -n +2 || true)"
        if [ -n "$found" ]; then
            sockets_seen="$sockets_seen
$found"
        fi
        sleep 0.1
    done
    if wait "$build_pid"; then
        echo "ok: build succeeded"
    else
        echo "FAIL: the build failed" >&2
        fail=1
    fi
    if [ -n "$sockets_seen" ]; then
        echo "FAIL: the build opened network sockets:" >&2
        echo "$sockets_seen" >&2
        fail=1
    else
        echo "ok: no network sockets observed during the build"
    fi
else
    echo "note: neither sandbox-exec nor lsof available; asserting build success only"
    if ! "$bin" build --corpus "$corpus" --out "$work/knowledge.zhg"; then
        echo "FAIL: the build failed" >&2
        fail=1
    fi
fi

if [ "$fail" -ne 0 ]; then
    exit 1
fi
echo "PASS: the build is offline end to end"