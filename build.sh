#!/usr/bin/env bash
# Build test programs: goosew to direct memory64 Wasm, then wtime-aot to a
# static Linux ELF in build/. GOOSE_OPT selects -O0 or -O2 (the default).
set -euo pipefail
cd "$(dirname "$0")"
if [[ $(uname -sm) != "Linux x86_64" ]]; then
    echo "The pinned build tools require Linux x86-64" >&2
    exit 1
fi

opt=${GOOSE_OPT:--O2}
case "$opt" in -O0|-O2) ;; *) echo "GOOSE_OPT must be -O0 or -O2" >&2; exit 2 ;; esac
mkdir -p build/tools

unpack() {
    local url="$1" sha="$2" dir="build/tools/$2" stage
    if [[ ! -d "$dir" ]]; then
        stage=$(mktemp -d build/tools/new.XXXXXXXX)
        curl -fsSL --retry 3 "$url" -o "$stage/archive"
        echo "$sha  $stage/archive" | sha256sum --check --status
        mkdir "$stage/tree"
        tar -xzf "$stage/archive" -C "$stage/tree"
        mv "$stage/tree" "$dir"
        rm -r "$stage"
    fi
}

goosew=${GOOSEW:-}
if [[ -z "$goosew" ]]; then
    pkg=goose-to-wasm-v2026.6-19-linux-x64
    sha=3e54da89c416bca3ab44ab0b489aab21577efb2eaa9020f145a6cea180f0a204
    unpack "https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-19/$pkg.tar.gz" "$sha"
    goosew="build/tools/$sha/$pkg/bin/goosew"
fi
wtime=${WTIME_AOT:-}
if [[ -z "$wtime" ]]; then
    sha=1956ca338902ad0500a88e5eae6175e3a6d82d78ddd7e0bada488abba69bd2b0
    unpack "https://github.com/mewhhaha/wtime/releases/download/v0.18.39/wtime-aot-v0.18.39-x86_64-unknown-linux-gnu.tar.gz" "$sha"
    wtime="build/tools/$sha/wtime-aot"
fi

if [[ $# == 0 ]]; then set -- src/unicode_probe.goose src/font_probe.goose src/example.goose; fi
for source in "$@"; do
    out="build/$(basename "$source" .goose)$opt"
    # With several jobs, this goosew can miss a lifetime error in functions that
    # call each other: https://github.com/mewhhaha/goose-to-wasm/pull/62
    "$goosew" "$source" --check --jobs 1
    # The default pooled stacks make shaping 3 to 5 times slower in v2026.6-19.
    "$goosew" "$source" --target wasm-direct --wasm-bundled-host --wasm-memory64 \
        --wasm-fixed-regions --wasm-max-pages 65536 "$opt" -o "$out.wasm"
    "$wtime" "$out.wasm" --backend x64 --guard-pages -o "$out.elf"
done
