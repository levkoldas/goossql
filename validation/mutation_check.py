#!/usr/bin/env python3
"""Mutation testing verification (Specification §25).

Verifies that deliberately breaking four critical safeguards causes the
corresponding production unit test suite to FAIL:
  1. Page CRC32C checksum verification (src/page.goose -> tests/unit/pages.goose)
  2. Canonical key comparison predicate (src/key.goose -> tests/unit/keys.goose)
  3. Row directory payload length check (src/value.goose -> tests/unit/values.goose)
  4. Commit-order main-file sync barrier (src/recovery.goose -> tests/unit/recovery.goose)

Operates exclusively inside a temporary scratch copy under build/tools/tmp/ and
never mutates the repository working tree.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[1]

MUTATIONS = [
    {
        "name": "page-checksum",
        "safeguard": "checksum",
        "file": "src/page.goose",
        "old": "if checksum != read_u32(bytes, 32) { return DecodedHeader { status: CORRUPT }; }",
        "new": "if false && checksum != read_u32(bytes, 32) { return DecodedHeader { status: CORRUPT }; }",
        "test": "tests/unit/pages.goose",
    },
    {
        "name": "key-comparison",
        "safeguard": "comparison_predicate",
        "file": "src/key.goose",
        "old": "if left[i] < right[i] { return -1; }\n        if left[i] > right[i] { return 1; }",
        "new": "if left[i] < right[i] { return 1; }\n        if left[i] > right[i] { return -1; }",
        "test": "tests/unit/keys.goose",
    },
    {
        "name": "row-length-check",
        "safeguard": "length_check",
        "file": "src/value.goose",
        "old": "if value_bytes != bytes.len - values || gs_page::read_u32(bytes,8) != 0 { return RowDirectory { status: CORRUPT }; }",
        "new": "if gs_page::read_u32(bytes,8) != 0 { return RowDirectory { status: CORRUPT }; }",
        "test": "tests/unit/values.goose",
    },
    {
        "name": "commit-order-barrier",
        "safeguard": "commit_order_barrier",
        "file": "src/recovery.goose",
        "old": "status = adapter.sync_file(context.file,error);\n        if status != 0 { result = failure(status,error,MAIN_SYNC); }",
        "new": "status = 0;\n        if status != 0 { result = failure(status,error,MAIN_SYNC); }",
        "test": "tests/unit/recovery.goose",
    },
]


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def populate_workspace(dst: Path) -> None:
    for rel in ("src", "tests", "validation", "platform", "include"):
        shutil.copytree(ROOT / rel, dst / rel, ignore=shutil.ignore_patterns("__pycache__", "*.pyc"))


def run_unit(goose: Path, workspace: Path, test_rel: str, binary: Path, env: dict[str, str]) -> subprocess.CompletedProcess:
    build = subprocess.run(
        [str(goose), "build", str(workspace / test_rel), "-o", str(binary)],
        cwd=str(workspace),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=120,
    )
    if build.returncode != 0:
        raise RuntimeError(f"failed to compile {test_rel}: {build.stderr}")
    return subprocess.run(
        [str(binary)],
        cwd=str(workspace),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=120,
    )


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--goose", type=Path, default=ROOT / "build/tools/goose-v2026.5/goose")
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()

    goose = args.goose.resolve()
    output = args.output.resolve()
    if ROOT not in output.parents:
        parser.error("output must be inside this repository")
    output.mkdir(parents=True, exist_ok=False)

    tmp_root = ROOT / "build/tools/tmp"
    tmp_root.mkdir(parents=True, exist_ok=True)
    env = os.environ.copy()
    env["TMPDIR"] = str(tmp_root)

    evidence = {
        "status": "failed",
        "goose_sha256": sha256_file(goose),
        "harness_sha256": sha256_file(Path(__file__).resolve()),
        "mutants": [],
    }

    try:
        with tempfile.TemporaryDirectory(prefix="mutation-", dir=tmp_root) as scratch_str:
            scratch = Path(scratch_str)
            ws = scratch / "ws"
            populate_workspace(ws)
            for item in MUTATIONS:
                target = ws / item["file"]
                original = target.read_text(encoding="utf-8")
                occurrences = original.count(item["old"])
                if occurrences != 1:
                    raise RuntimeError(f"{item['name']}: expected 1 match in {item['file']}, found {occurrences}")
                baseline_bin = scratch / f"base-{item['name']}"
                baseline = run_unit(goose, ws, item["test"], baseline_bin, env)
                if baseline.returncode != 0:
                    raise RuntimeError(f"{item['name']}: baseline test {item['test']} failed: {baseline.stderr}")
                mutated = original.replace(item["old"], item["new"], 1)
                target.write_text(mutated, encoding="utf-8")
                try:
                    mutant_bin = scratch / f"mut-{item['name']}"
                    result = run_unit(goose, ws, item["test"], mutant_bin, env)
                finally:
                    target.write_text(original, encoding="utf-8")
                killed = result.returncode != 0
                record = {
                    "name": item["name"],
                    "safeguard": item["safeguard"],
                    "file": item["file"],
                    "test": item["test"],
                    "baseline_exit": baseline.returncode,
                    "mutant_exit": result.returncode,
                    "killed": killed,
                    "mutant_stderr_tail": result.stderr.strip().splitlines()[-3:] if result.stderr else [],
                }
                evidence["mutants"].append(record)
                if not killed:
                    raise RuntimeError(f"SURVIVING MUTANT {item['name']}: {item['test']} still exited 0!")
        evidence["status"] = "passed"
    finally:
        (output / "evidence.json").write_text(json.dumps(evidence, indent=2) + "\n", encoding="utf-8")

    print(output / "evidence.json")
    return 0 if evidence["status"] == "passed" else 1


if __name__ == "__main__":
    sys.exit(main())
