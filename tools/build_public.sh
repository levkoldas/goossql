#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
: "${GOOSE:=./build/tools/goose-v2026.5/goose}"
: "${CC:=cc}"
: "${AR:=ar}"
: "${CFLAGS:=-O2}"
mkdir -p build/public
: > build/public/build-commands.jsonl
python3 validation/decoder/registry.py --check
record() {
    python3 bench/build_metadata.py --command-log build/public/build-commands.jsonl -- "$@"
}
record "$GOOSE" -o build/public/goossql_generated.c --header build/public/goossql_generated.h --standalone src/c_api.goose
shared_flags=''
case "$(uname -s)" in
    Linux) platform=linux; libraries='-lm -pthread'; shared=libgoossql.so; rpath='$ORIGIN' ;;
    Darwin)
        platform=macos; libraries='-lm -pthread'; shared=libgoossql.dylib; rpath='@loader_path'
        python3 tests/abi/public_exports.py --darwin-export-list build/public/exports.txt
        shared_flags='-Wl,-exported_symbols_list,build/public/exports.txt -Wl,-install_name,@rpath/libgoossql.dylib'
        ;;
    *) printf '%s\n' 'Build this native target with its platform toolchain; this recipe supports Linux/macOS.' >&2; exit 1 ;;
esac
record python3 tools/sdk_version.py --goose "$GOOSE" --cc "$CC" --ar "$AR" --cflags="$CFLAGS" \
    --generated-c build/public/goossql_generated.c --generated-header build/public/goossql_generated.h \
    --platform "$platform" --output build/public/goossql_sdk_version.h
for source in build/public/goossql_generated.c platform/public.c platform/public_records.c platform/native.c platform/ffi.c platform/crc32c.c platform/host.c platform/arrow.c platform/trace.c "platform/$platform/io.c"; do
    object="build/public/$(basename "$source" .c).o"
    record "$CC" -std=c11 $CFLAGS -fPIC -fvisibility=hidden -DGOOSSQL_BUILDING_LIBRARY -fno-fast-math -ffp-contract=off -Ibuild/public -c "$source" -o "$object" -pthread
done
objects='build/public/goossql_generated.o build/public/public.o build/public/public_records.o build/public/native.o build/public/ffi.o build/public/crc32c.o build/public/host.o build/public/arrow.o build/public/trace.o build/public/io.o'
record "$AR" rcs build/public/libgoossql.a $objects
record "$CC" -shared $objects -o "build/public/$shared" $libraries $shared_flags
python3 tests/abi/public_exports.py "build/public/$shared"
for fixture in public_consumer public_host_batch public_cancel public_administration public_many public_trace; do
    record "$CC" -std=c11 $CFLAGS -Wall -Wextra -Werror -Iinclude "tests/abi/$fixture.c" build/public/libgoossql.a -o "build/public/$fixture-static" $libraries
    record "$CC" -std=c11 $CFLAGS -Wall -Wextra -Werror -Iinclude "tests/abi/$fixture.c" -Lbuild/public -lgoossql "-Wl,-rpath,$rpath" -o "build/public/$fixture-shared" $libraries
done
python3 bench/build_metadata.py --collect build/public/build-commands.jsonl --compiler "$CC" --cflags="$CFLAGS" \
    --engine build/public/libgoossql.a --goose "$GOOSE" --sdk-version build/public/goossql_sdk_version.json \
    --sdk-shared "build/public/$shared" --output build/public/build-metadata.json
