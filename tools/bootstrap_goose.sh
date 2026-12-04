#!/bin/sh
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
release=v2026.5
revision=3fcfb2fd38d8b96d21d7e6baa32c666ce0d60d22
source="$root/build/tools/goose-$release-source"
build="$root/build/tools/goose-$release"
export GOOSE_HOME="$root/build/tools/goose-$release-home"
if [ ! -d "$source" ]; then
    mkdir -p "$source"
    git init -q "$source"
    git -C "$source" fetch --depth=1 https://github.com/aardappel/goose "$revision"
    git -C "$source" checkout --detach -q FETCH_HEAD
fi
head=$(git -C "$source" rev-parse --verify HEAD)
changes=$(git -C "$source" status --porcelain)
if [ "$head" != "$revision" ] || [ -n "$changes" ]; then
    printf '%s\n' "Refusing to build from a modified or mismatched Goose checkout: $source" >&2
    exit 1
fi
cmake -S "$source" -B "$build" -DCMAKE_BUILD_TYPE=Release -DGOOSE_VERSION="$release"
cmake --build "$build" -j2
"$build/goose" run "$root/tools/compiler_components.goose" --debug
