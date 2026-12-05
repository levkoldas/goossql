#!/bin/sh
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
release=v2026.5
revision=3fcfb2fd38d8b96d21d7e6baa32c666ce0d60d22
source="$root/build/tools/goose-$release-source"
build="$root/build/tools/goose-$release"
build_source="$root/build/tools/goose-$release-build-source"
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
# Keep the pinned checkout untouched. The concrete-layout patch fixes a
# compiler crash in the source-package consumer; it does not skip borrow checks.
archive=$(mktemp "$root/build/tools/goose-$release.XXXXXX")
trap 'rm -f "$archive"' 0
git -C "$source" archive "$revision" > "$archive"
mkdir -p "$build_source"
tar -xf "$archive" -C "$build_source"
patch -d "$build_source" -p1 < "$root/tools/goose-component-roots.patch"
patch -d "$build_source" -p1 < "$root/tools/goose-native-dependencies.patch"
patch -d "$build_source" -p1 < "$root/tools/goose-binary64-alignment.patch"
cmake --fresh -S "$build_source" -B "$build" -DCMAKE_BUILD_TYPE=Release -DGOOSE_VERSION="$release-goossql"
cmake --build "$build" -j2
"$build/goose" run "$root/tools/compiler_components.goose" --debug
mkdir -p "$root/build/tools/tmp"
python3 "$root/tools/compiler_native_dependencies.py" "$build/goose" "$root/build/tools/tmp"
