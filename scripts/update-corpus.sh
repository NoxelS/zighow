#!/usr/bin/env bash
#
# Refresh the vendored Zig documentation corpus. Development only.
#
# Neither `make build` nor the `zighow` binary runs this script; the corpus is
# committed under vendor/zig-0.17.1/ and the tool never downloads anything.
#
# The corpus is pinned twice: by the hashes below and by
# vendor/zig-0.17.1/manifest.json, which the binary verifies before it builds a
# graph. Zig regenerates its documentation in place, so a refresh can
# legitimately produce different bytes. When that happens, update the pins here
# and in manifest.json in the same commit, on purpose.

set -euo pipefail

version=0.17.1
base="https://ziglang.org/documentation/${version}"
dest="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)/vendor/zig-${version}"

langref_sha256=253e0d40c3bdecdec02b19f3e19fffcd0270b1197bf86662efff2a1536a01337
sources_sha256=14dd4ebe11350a8a34112fc9ed2f9948f7d0005454eba5cea582cbc07761cb73

# name|url|sha256
files=(
    "langref.html|${base}/|${langref_sha256}"
    "sources.tar|${base}/std/sources.tar|${sources_sha256}"
)

usage() {
    cat <<'EOF'
Usage: scripts/update-corpus.sh [--force]

Downloads the pinned Zig 0.17.1 documentation corpus into
vendor/zig-0.17.1/. Existing files are only replaced with --force.

This is a development helper. The build and the binary never run it.
EOF
}

sha256() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d' ' -f1
    else
        shasum -a 256 "$1" | cut -d' ' -f1
    fi
}

force=false
case "${1:-}" in
    --force) force=true ;;
    "") ;;
    -h | --help) usage; exit 0 ;;
    *)
        echo "error: unknown argument: ${1}" >&2
        usage >&2
        exit 2
        ;;
esac

work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT

mkdir -p "${dest}"

for entry in "${files[@]}"; do
    IFS='|' read -r name url expected <<<"${entry}"
    target="${dest}/${name}"

    if [[ -e "${target}" && "${force}" != true ]]; then
        echo "error: ${target} exists; pass --force to replace it" >&2
        exit 1
    fi

    echo "downloading ${url}"
    curl --fail --silent --show-error --location --output "${work}/${name}" "${url}" || exit 1

    actual="$(sha256 "${work}/${name}")"
    if [[ "${actual}" != "${expected}" ]]; then
        echo "error: ${name} hashed ${actual}, pinned ${expected}" >&2
        echo "note: upstream changed; update the pins here and in manifest.json in" >&2
        echo "      the same commit, then re-run with --force" >&2
        exit 1
    fi

    mv "${work}/${name}" "${target}"
    echo "vendored ${name} ($(wc -c <"${target}" | tr -d ' ') bytes, sha256 ${actual})"
done
