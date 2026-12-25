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
    pkg=goose-to-wasm-v2026.6-25-linux-x64
    sha=ba5cd0b5590651c7c8708f4aad5e3de1ab466642d9e9b05a7cb65f87812c4d77
    unpack "https://github.com/mewhhaha/goose-to-wasm/releases/download/v2026.6-25/$pkg.tar.gz" "$sha"
    goosew="build/tools/$sha/$pkg/bin/goosew"
fi
wtime=${WTIME_AOT:-}
if [[ -z "$wtime" ]]; then
    sha=6c2a5669b9160bdf1ce2d47b8738cf2a0e42525a3524289a272e729ba62fcd28
    unpack "https://github.com/mewhhaha/wtime/releases/download/v0.18.52/wtime-aot-v0.18.52-x86_64-unknown-linux-gnu.tar.gz" "$sha"
    wtime="build/tools/$sha/wtime-aot"
fi

if [[ $# == 0 ]]; then set -- src/unicode_probe.goose src/font_probe.goose src/example.goose; fi
for source in "$@"; do
    out="build/$(basename "$source" .goose)$opt"
    # The default pooled stacks made shaping 3 to 5 times slower in v2026.6-19.
    "$goosew" "$source" --target wasm-direct --wasm-bundled-host --wasm-memory64 \
        --wasm-fixed-regions --wasm-max-pages 65536 "$opt" -o "$out.wasm"
    "$wtime" "$out.wasm" --backend x64 --guard-pages -o "$out.elf"
done
