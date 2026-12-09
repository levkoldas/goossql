#!/usr/bin/env python3
"""Cross-link the current SDK for Windows x64 and macOS arm64; do not execute it."""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from bench.build_metadata import identity


def executable(name):
    path = shutil.which(name)
    if path is None:
        raise FileNotFoundError(f"cross SDK tool is not on PATH: {name}")
    return Path(path).absolute()


def run(log, command, output=None):
    argv = [str(arg) for arg in command]
    with log.open("ab") as trace:
        trace.write(("+ " + shlex.join(argv) + "\n").encode())
        trace.flush()
        if output is None:
            subprocess.run(argv, cwd=ROOT, stdout=trace, stderr=subprocess.STDOUT, timeout=600, check=True)
        else:
            with output.open("xb") as capture:
                subprocess.run(argv, cwd=ROOT, stdout=capture, stderr=subprocess.STDOUT, timeout=600, check=True)
    return output.read_text(encoding="utf-8") if output is not None else None


def exact_exports(output, platform, expected):
    if platform == "windows":
        names = re.findall(r"^\s*Name: (\S+)$", output, re.MULTILINE)
        names = ["_" + name for name in names]
    else:
        names = re.findall(r"^0x[0-9A-Fa-f]+\s+(\S+)", output, re.MULTILINE)
    if len(names) != len(expected) or set(names) != expected:
        raise ValueError(f"{platform} exports: missing={sorted(expected - set(names))}; "
                         f"unexpected={sorted(set(names) - expected)}; entries={len(names)}")
    return sorted(names)


def darwin_link(log, tools, static_link, expected, objects, output):
    # Use the runtime archive Zig actually supplied for the target consumer;
    # cache digests and SDK paths are not stable tool interfaces.
    driver_links = [shlex.split(line) for line in static_link.splitlines() if line.startswith("zig ld ")]
    if len(driver_links) != 1:
        raise ValueError(f"expected one Darwin driver link command; found {len(driver_links)}")
    arguments = driver_links[0]
    version = arguments.index("-platform_version")
    deployment = arguments[version + 1:version + 4]
    runtimes = [arg for arg in arguments if Path(arg).name == "libcompiler_rt.a"]
    if len(runtimes) != 1 or deployment[:2] != ["macos", "15.0.0"]:
        raise ValueError(f"unexpected Darwin link inputs: {deployment}, {runtimes}")
    runtime = (ROOT / runtimes[0]).resolve(strict=True)
    env = run(log, [tools["zig"], "env"], output.parent / "zig-env.txt")
    libdir = re.search(r'^\s*\.lib_dir = ("[^\n]*"),$', env, re.MULTILINE)
    if libdir is None:
        raise ValueError("Zig did not report its target SDK library directory")
    stub = Path(json.loads(libdir[1])) / "libc/darwin/libSystem.tbd"
    run(log, [tools["ld64.lld"], "-Z", "-arch", "arm64", "-dylib", "-platform_version", *deployment,
              "-install_name", "@rpath/libgoossql.dylib", "-exported_symbols_list", expected,
              "-o", output, *objects, stub, runtime])
    return {"libSystem": identity(stub), "compiler_runtime": identity(runtime)}


def build_target(output, platform, target, tools, goose, generated, expected_file, expected):
    directory = output / platform
    directory.mkdir()
    log = directory / "build.log"
    log.touch(exist_ok=False)
    run(log, [tools["zig"], "version"])
    driver = [tools["zig"], "cc", "--target=" + target]
    library_flags = ["-std=c11", "-O2", "-fPIC", "-fvisibility=hidden", "-DGOOSSQL_BUILDING_LIBRARY",
                     "-fno-fast-math", "-ffp-contract=off", "-I" + str(directory), "-I" + str(output)]
    version_header = directory / "goossql_sdk_version.h"
    run(log, [sys.executable, "tools/sdk_version.py", "--goose", goose, "--cc", tools["zig"],
              "--cc-arg=cc", "--cc-arg=--target=" + target, "--ar", tools["llvm-ar"], "--platform", platform,
              "--cflags=" + shlex.join(library_flags), "--generated-c", generated,
              "--generated-header", generated.with_suffix(".h"), "--output", version_header])
    sources = [generated, *(Path("platform") / name for name in
               ("public.c", "public_records.c", "native.c", "ffi.c", "crc32c.c", "host.c", "arrow.c", "trace.c", f"{platform}/io.c"))]
    objects = []
    for source in sources:
        object_file = directory / (source.stem + ".o")
        run(log, [*driver, *library_flags, "-c", source, "-o", object_file])
        objects.append(object_file)
    archive = directory / "libgoossql.a"
    run(log, [tools["llvm-ar"], "rcs", archive, *objects])
    windows = platform == "windows"
    libraries = ["-lntdll", "-lbcrypt", "-ladvapi32"] if windows else ["-lm", "-pthread"]
    consumer = directory / ("administration-static.exe" if windows else "administration-static")
    consumer_link = run(log, [*driver, "-v", "-std=c11", "-O2", "-UNDEBUG", "-Wall", "-Wextra", "-Werror", "-Iinclude",
                             "tests/abi/public_administration.c", archive, *libraries, "-o", consumer],
                        directory / "consumer-link.txt")
    shared = directory / ("goossql.dll" if windows else "libgoossql.dylib")
    if windows:
        run(log, [*driver, "-shared", "-o", shared, *objects, *libraries])
        extra = {}
        exports = [tools["llvm-readobj"], "--coff-exports"]
        headers = [tools["llvm-readobj"], "--file-headers"]
        markers = ["IMAGE_FILE_MACHINE_AMD64"]
    else:
        run(log, [tools["ld64.lld"], "--version"])
        extra = darwin_link(log, tools, consumer_link, expected_file, objects, shared)
        exports = [tools["llvm-objdump"], "--macho", "--exports-trie"]
        headers = [tools["llvm-objdump"], "--macho", "--private-headers"]
        markers = ["ARM64", "DYLIB", "@rpath/libgoossql.dylib", "minos 15.0\n"]
    header_text = run(log, [*headers, shared], directory / "headers.txt")
    if not all(marker in header_text for marker in markers):
        raise ValueError(f"unexpected {platform} library header; see {directory / 'headers.txt'}")
    symbols = exact_exports(run(log, [*exports, shared], directory / "exports.txt"), platform, expected)
    return {"target": target, "exports": symbols, "executed": False, "native_qualification_claimed": False,
            "target_link_inputs": extra, "sdk_fingerprint": identity(version_header.with_suffix(".json")),
            "artifacts": {file.name: identity(file) for file in (archive, shared, consumer)}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--goose", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()
    goose = args.goose.resolve(strict=True)
    output = args.output.resolve()
    output.mkdir()
    tools = {name: executable(name) for name in ("zig", "llvm-ar", "ld64.lld", "llvm-readobj", "llvm-objdump")}
    for name, path in (("ZIG_GLOBAL_CACHE_DIR", ROOT / "build/tools/zig-cache"), ("TMPDIR", ROOT / "build/tools/tmp")):
        path.mkdir(parents=True, exist_ok=True)
        os.environ[name] = str(path)
    log = output / "generate.log"
    generated = output / "goossql_generated.c"
    header = generated.with_suffix(".h")
    run(log, [goose, "-o", generated, "--header", header, "--standalone", "src/c_api.goose"])
    expected_file = output / "expected-symbols.txt"
    run(log, [sys.executable, "tests/abi/public_exports.py", "--darwin-export-list", expected_file])
    expected = set(expected_file.read_text(encoding="ascii").splitlines())
    with ThreadPoolExecutor(max_workers=2) as pool:
        tasks = [pool.submit(build_target, output, platform, target, tools, goose, generated, expected_file, expected)
                 for platform, target in (("windows", "x86_64-windows-gnu"), ("macos", "aarch64-macos.15.0"))]
        results = [task.result() for task in tasks]
    harness = identity(Path(__file__).resolve())
    evidence = {"status": "passed", "scope": "cross-link and exports only", "goose": identity(goose),
                "generated_core": identity(generated), "generated_header": identity(header), "harness": harness,
                "tools": {name: identity(path) for name, path in tools.items()}, "targets": results}
    (output / "evidence.json").write_text(json.dumps(evidence, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(f"Both target SDKs and assertion-enabled consumers linked; {len(expected)} exact exports each; no target execution: {output}")


if __name__ == "__main__":
    main()
