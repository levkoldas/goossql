#!/usr/bin/env python3
"""Run bounded, isolated libFuzzer campaigns and retain reproducible artifacts."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess

from format_seeds import corpora as format_corpora

ROOT = Path(__file__).resolve().parents[2]
SQL_SEEDS = {
    "point": b"SELECT s,b FROM t WHERE id=2",
    "branches": b"SELECT CASE WHEN b THEN n/5 ELSE COALESCE(n,-1) END FROM t",
    "join": b"SELECT a.id,z.s FROM t a LEFT JOIN t z ON a.n=z.n ORDER BY a.id",
    "set": b"SELECT id FROM t WHERE b UNION ALL SELECT id FROM t WHERE NOT b ORDER BY id",
    "window": b"SELECT SUM(n) OVER (ORDER BY id ROWS BETWEEN 1 PRECEDING AND CURRENT ROW) FROM t",
    "recursion": b"WITH RECURSIVE r(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM r) SELECT i FROM r",
    "parameter": b"SELECT CAST(:name AS TEXT), CAST(? AS BIGINT)",
    "json": b"SELECT JSON_EXISTS('{\"q\":null}','/q'),JSON_VALUE_BIGINT('[2]','/0')",
    "insert": b"INSERT INTO t VALUES(4,2,'new',TRUE) RETURNING s,n",
    "update": b"UPDATE t SET n=n+1 WHERE id=1 RETURNING n",
    "delete": b"DELETE FROM t WHERE id=2 RETURNING id",
    "transaction": b"BEGIN",
    "alter": b"ALTER TABLE t ADD COLUMN g BIGINT GENERATED ALWAYS AS(n*2) VIRTUAL",
    "partial": b"CREATE INDEX part ON t((n+1)) INCLUDE(s) WHERE b",
    "trigger": b"CREATE TRIGGER audit AFTER UPDATE ON t BEGIN UPDATE t SET n=3 WHERE id=2; END",
    "bad_utf8": b"SELECT '\xed\xa0\x80'",
    "embedded_nul": b"SELECT 'abc\0xyz'",
    "unclosed": b"SELECT 1 /*",
    "truncated": b"WITH RECURSIVE r AS (SELECT",
}
JSON_SEEDS = {
    "empty_document": b"\0",
    "array": b"\0[null,\"\",false,1e+02,[{}]]",
    "object": b'\0{"\\u0000":"\\ud83d\\udc1f","x/y":true}',
    "duplicate": b'\0{"seen":1,"\\u0073een":2}',
    "bad_surrogate": b'\0"\\ud800\\u0061"',
    "truncated_number": b"\0[1e-]",
    "trailing_document": b"\0{} null",
    "container_depth_limit": b"\0" + b"[" * 257 + b"1" + b"]" * 257,
    "ptr_root": b"\1",
    "ptr_null": b"\1/a",
    "ptr_escape": b"\1/a~1b/~0",
    "ptr_utf8": b"\1/\xc3\xa9",
    "ptr_nul": b"\1/\0",
    "ptr_array": b"\1/v/0",
    "ptr_bad_index": b"\1/v/00",
    "ptr_bad_escape": b"\1/missing/~2",
    "ptr_bad_utf8": b"\1/\xed\xa0\x80",
}
PROVIDER_SEEDS = {
    name: bytes((mode, 6, 0b1010010, 97))
    for mode, name in enumerate(("typed", "zero_rows", "short_column", "bitmap_tail", "offset_origin",
                                 "invalid_boolean", "invalid_utf8", "descriptor_mismatch"))
}
ARROW_SEEDS = {"one_row_batches": b"\0\1", "all_rows": b"\3\1\4", "tight_budget": b"\0\0",
               "detached_foreign": b"\0\1\7\1\2\3\1"}
PUBLIC_CORPORA = {"sql-prepare": SQL_SEEDS, "sql-lifecycle": SQL_SEEDS, "json-pointer": JSON_SEEDS,
                  "provider-batch": PROVIDER_SEEDS, "arrow-ownership": ARROW_SEEDS}
PUBLIC_LIMITS = {"provider-batch": 4, "arrow-ownership": 7}
FORMAT_LIMITS = {"row-format": 4096, "page-format": 4096, "journal-format": 24576,
                 "journal-recovery": 24576, "schema-expression": 4096, "spill-format": 8192}


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("binaries", nargs="+", type=Path, metavar="FUZZER")
    args = parser.parse_args()
    names = [binary.name for binary in args.binaries]
    known = PUBLIC_CORPORA.keys() | FORMAT_LIMITS.keys()
    if len(set(names)) != len(names) or any(name not in known for name in names):
        parser.error("provide distinct known fuzz targets: " + ", ".join(sorted(known)))
    corpora = {**PUBLIC_CORPORA, **format_corpora()} if FORMAT_LIMITS.keys() & set(names) else PUBLIC_CORPORA
    output = args.output.resolve()
    if ROOT not in output.parents:
        parser.error("output must be a new directory inside the repository")
    output.mkdir()
    env = {**os.environ, "ASAN_OPTIONS": "detect_leaks=1:abort_on_error=1", "UBSAN_OPTIONS": "print_stacktrace=1:halt_on_error=1"}
    report = {"environment": {k: env[k] for k in ("ASAN_OPTIONS", "UBSAN_OPTIONS")}, "runs": {}}
    try:
        for binary in args.binaries:
            directory = output / binary.name
            directory.mkdir()
            seed_corpus = directory / "seeds"
            seed_corpus.mkdir()
            seeds = corpora[binary.name]
            for name, payload in seeds.items():
                (seed_corpus / name).write_bytes(payload)
            executable = Path(shutil.copy2(binary, directory / "runner"))
            corpus = directory / "corpus"
            corpus.mkdir()
            command = [str(executable), str(corpus), str(seed_corpus), "-seed=20261117", "-runs=2400", "-timeout=8",
                       "-max_total_time=120", f"-max_len={FORMAT_LIMITS.get(binary.name, PUBLIC_LIMITS.get(binary.name, 4096))}",
                       "-rss_limit_mb=1536", "-print_final_stats=1",
                       f"-artifact_prefix={directory}/"]
            record = {"binary_sha256": digest(executable), "command": command, "returncode": None,
                      "seed_corpus": {name: digest(seed_corpus / name) for name in seeds}}
            report["runs"][binary.name] = record
            with (directory / "run.log").open("xb") as log:
                child = subprocess.run(command, cwd=ROOT, env=env, stdout=log, stderr=subprocess.STDOUT, timeout=135, check=False)
            record["returncode"] = child.returncode
            if child.returncode != 0:
                raise SystemExit(f"{binary.name} failed ({child.returncode}); see {directory / 'run.log'}")
            record["corpus_sha256"] = {p.name: digest(p) for p in sorted(corpus.iterdir())}
            print(f"{binary.name} passed; raw campaign: {directory / 'run.log'}", flush=True)
    finally:
        (output / "evidence.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
