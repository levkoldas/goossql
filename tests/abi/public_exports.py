#!/usr/bin/env python3
"""Check the built SDK's dynamic symbols against its current public headers."""
import argparse
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
DECLARATION = re.compile(r"^(?:GS_API\s+)?(?:int32_t|uint64_t|void)\s+(gs_[A-Za-z0-9_]+)\s*\(", re.MULTILINE)


def public_names():
    names = set()
    for name in ("goossql.h", "goossql_host.h", "goossql_arrow.h"):
        declarations = DECLARATION.findall((ROOT / "include" / name).read_text())
        if not declarations or names.intersection(declarations):
            raise AssertionError(f"missing or duplicate public declarations in {name}")
        names.update(declarations)
    return names


def dynamic_names(library):
    if sys.platform == "linux":
        command = ["nm", "--dynamic", "--defined-only", "--extern-only", "--format=posix", str(library)]
        prefix = ""
    elif sys.platform == "darwin":
        command = ["nm", "-g", "-U", "-j", str(library)]
        prefix = "_"
    else:
        raise RuntimeError("this native SDK export check requires Linux or macOS nm")
    output = subprocess.check_output(command, text=True, timeout=30)
    names = set()
    for line in output.splitlines():
        name = line.split()[0]
        if prefix:
            if not name.startswith(prefix):
                raise AssertionError(f"unexpected Mach-O symbol spelling: {name}")
            name = name[len(prefix):]
        names.add(name)
    return names


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("library", nargs="?", type=Path)
    parser.add_argument("--darwin-export-list", type=Path)
    args = parser.parse_args()
    expected = public_names()
    if args.darwin_export_list is not None:
        if args.library is not None:
            parser.error("choose a library check or Darwin export-list generation, not both")
        args.darwin_export_list.write_text("".join(f"_{name}\n" for name in sorted(expected)))
        return
    if args.library is None:
        parser.error("a library is required for export verification")
    actual = dynamic_names(args.library.resolve(strict=True))
    missing = sorted(expected - actual)
    unexpected = sorted(actual - expected)
    if missing or unexpected:
        raise AssertionError(f"missing public exports: {missing}; unexpected exports: {unexpected}")
    print(f"exact public shared-library boundary: {len(expected)} exports; no private symbols")


if __name__ == "__main__":
    main()
