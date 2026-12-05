#!/usr/bin/env python3
"""Execute the actual compiler argv and record content-addressed build evidence.

Native make recipe: python3 bench/build_metadata.py --output FILE --cflags FLAGS
--engine build/public/libgoossql.a --goose TOOL -- COMMAND [ARG ...].
SDK flags are unknown unless supplied from its own build record, not inferred
from this driver's CFLAGS.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
BUILD_ENVIRONMENT = ("CPATH", "C_INCLUDE_PATH", "LIBRARY_PATH", "COMPILER_PATH", "SOURCE_DATE_EPOCH", "SDKROOT", "MACOSX_DEPLOYMENT_TARGET")


def build_environment():
    return {key: os.environ[key] for key in BUILD_ENVIRONMENT if key in os.environ}


def identity(path):
    path = Path(path).resolve()
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1048576), b""):
            digest.update(block)
    return {"path": str(path), "bytes": path.stat().st_size, "sha256": digest.hexdigest()}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path)
    parser.add_argument("--cflags")
    parser.add_argument("--engine", type=Path)
    parser.add_argument("--goose", type=Path)
    parser.add_argument("--command-log", type=Path)
    parser.add_argument("--collect", type=Path)
    parser.add_argument("--compiler")
    parser.add_argument("--sdk-build-metadata", type=Path)
    parser.add_argument("--sdk-version", type=Path)
    parser.add_argument("--sdk-shared", type=Path)
    parser.add_argument("command", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    if (args.sdk_version is None) != (args.sdk_shared is None) or (args.sdk_version is not None and args.collect is None):
        parser.error("--sdk-version and --sdk-shared must be used together with --collect")
    command = args.command[1:] if args.command[:1] == ["--"] else args.command
    if args.command_log:
        log = args.command_log.resolve()
        log.relative_to(ROOT)
        if not command or args.collect or args.output:
            parser.error("--command-log requires only a command after --")
        result = subprocess.run(command, check=False)
        entry = {"argv": command, "cwd": str(Path.cwd()), "returncode": result.returncode,
                 "tool": identity(shutil.which(command[0]) or command[0])}
        with log.open("a", encoding="utf-8") as stream:
            stream.write(json.dumps(entry, sort_keys=True) + "\n")
        return result.returncode
    if not all((args.output, args.cflags is not None, args.engine, args.goose)):
        parser.error("--output, --cflags, --engine and --goose are required for metadata")
    if bool(command) == bool(args.collect):
        parser.error("use a compiler command after -- or --collect, exclusively")
    output = args.output.resolve()
    output.relative_to(ROOT)
    compiler_name = args.compiler or (command[0] if command else None)
    if compiler_name is None:
        parser.error("--collect requires --compiler")
    compiler = shutil.which(compiler_name)
    if compiler is None:
        parser.error(f"compiler executable not found: {compiler_name}")
    version = subprocess.run([compiler, "--version"], check=True, text=True, capture_output=True)
    commands = [json.loads(line) for line in args.collect.read_text().splitlines()] if args.collect else [command]
    if args.collect and (not commands or any(entry["returncode"] != 0 for entry in commands)):
        parser.error("collected build is empty or contains a failed command")
    sources = {path for pattern in ("bench/*.py", "bench/*.c", "bench/*.h", "bench/*.mk", "include/*.h", "tools/shell/*.c", "tools/shell/*.h") for path in ROOT.glob(pattern)}
    if args.collect:
        sources.update(path for pattern in ("src/*.goose", "src/*.build", "src/*.registry", "platform/**/*.c", "platform/**/*.h",
                                            "tools/build_public.sh", "tools/sdk_version.py", "validation/decoder/registry.py") for path in ROOT.glob(pattern))
    record = {"version": 1, "cwd": str(Path.cwd()), "commands": commands, "cflags": args.cflags,
              "compiler": {**identity(compiler), "version": version.stdout + version.stderr},
              "engine": identity(args.engine), "goose": identity(args.goose),
              "sources": {str(path.relative_to(ROOT)): identity(path) for path in sorted(sources)},
              "environment": build_environment(),
              "sdk_build": {"status": "self_recorded", "reason": "this record contains the SDK build's actual successful command log"} if args.collect else {"status": "unavailable", "reason": "SDK build flags not recorded by its builder"}}
    if args.sdk_version is not None:
        record["sdk_version"] = {"identity": identity(args.sdk_version), "record": json.loads(args.sdk_version.read_text())}
        record["shared_library"] = identity(args.sdk_shared)
    if args.sdk_build_metadata:
        record["sdk_build"] = {"identity": identity(args.sdk_build_metadata), "record": json.loads(args.sdk_build_metadata.read_text())}
    returncode = subprocess.run(command, check=False).returncode if command else 0
    record["returncode"] = returncode
    if command and "-o" in command and returncode == 0:
        record["artifact"] = identity(command[command.index("-o") + 1])
        loader = shutil.which("ldd")
        if loader:
            dependencies = subprocess.run([loader, record["artifact"]["path"]], check=True, text=True, capture_output=True)
            paths = set()
            for line in dependencies.stdout.splitlines():
                for token in line.split():
                    if token.startswith("/") and Path(token).is_file():
                        paths.add(Path(token))
            record["dynamic_dependencies"] = {"resolver": identity(loader), "command": [loader, record["artifact"]["path"]],
                                               "raw": dependencies.stdout, "contents": [identity(path) for path in sorted(paths)]}
        else:
            record["dynamic_dependencies"] = {"status": "unavailable", "reason": "ldd not installed; linked dependency content identity not established"}
    output.parent.mkdir(parents=True, exist_ok=True)
    with output.open("w", encoding="utf-8") as stream:
        json.dump(record, stream, indent=2, sort_keys=True)
        stream.write("\n")
    return returncode


if __name__ == "__main__":
    sys.exit(main())
