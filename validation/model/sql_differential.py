#!/usr/bin/env python3
"""Seeded public-shell vs SQLite semantic checks, not a performance comparison.

Precedent: https://sqlite.org/sqllogictest/doc/trunk/about.wiki
Only the shared bounded BIGINT/TEXT/BOOLEAN subset is compared. SQLite BOOLEAN
integers are explicitly adapted to booleans; dates/decimals/overflow/durability
are not silently compared under SQLite's different rules. Every query has a
stable total order. Column labels are dialect-specific and excluded, but Goose
column types and all typed values are checked. O(seeds * queries * rows²) worst
case for this deliberately small join corpus; O(result log cap) memory.

All SQL, native stdout/stderr, expected results and tool identities are retained
inside a new repository-local evidence directory. Child log files are capped
by RLIMIT_FSIZE and execution has a wall-clock timeout. This Linux/POSIX harness
never changes native qualification or pretends an in-memory run is durable.
"""
import argparse
import hashlib
import json
from pathlib import Path
import platform
import random
import resource
import sqlite3
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
LOG_LIMIT = 16 * 1024 * 1024
# Query, independently specified output types. All values stay in signed i64.
QUERIES = [
    ("SELECT id,g,v,txt,flag FROM t ORDER BY id", ["BIGINT", "BIGINT", "BIGINT", "TEXT", "BOOLEAN"]),
    ("SELECT id,v+7,v*3,-v,COALESCE(v,0) FROM t ORDER BY id", ["BIGINT"] * 5),
    ("SELECT id,v>0,v IS NULL,flag AND (v>0),flag OR (v<0),NOT flag FROM t ORDER BY id", ["BIGINT"] + ["BOOLEAN"] * 5),
    ("SELECT id,CASE WHEN flag THEN v ELSE -v END FROM t ORDER BY id", ["BIGINT", "BIGINT"]),
    ("SELECT id FROM t WHERE v BETWEEN -10 AND 10 ORDER BY id", ["BIGINT"]),
    ("SELECT id FROM t WHERE NOT(v>0 OR flag) ORDER BY id", ["BIGINT"]),
    ("SELECT DISTINCT v FROM t ORDER BY v NULLS FIRST", ["BIGINT"]),
    ("SELECT id,v FROM t ORDER BY v DESC NULLS LAST,id LIMIT 7 OFFSET 2", ["BIGINT", "BIGINT"]),
    ("SELECT COUNT(*),COUNT(v),SUM(v),MIN(v),MAX(v) FROM t", ["BIGINT"] * 5),
    ("SELECT g,COUNT(*),COUNT(DISTINCT v),SUM(v) FROM t GROUP BY g ORDER BY g NULLS FIRST", ["BIGINT"] * 4),
    ("SELECT g,COUNT(*) FROM t GROUP BY g HAVING COUNT(*)>1 ORDER BY g NULLS FIRST", ["BIGINT", "BIGINT"]),
    ("SELECT txt,COUNT(*) FROM t GROUP BY txt ORDER BY txt NULLS LAST", ["TEXT", "BIGINT"]),
    ("SELECT t.id,u.id FROM t JOIN u ON t.g=u.g ORDER BY t.id,u.id", ["BIGINT", "BIGINT"]),
    ("SELECT t.id,u.id FROM t LEFT JOIN u ON t.g=u.g AND u.v>t.v ORDER BY t.id,u.id", ["BIGINT", "BIGINT"]),
    ("SELECT t.id,u.id FROM t CROSS JOIN u WHERE t.id<3 AND u.id<3 ORDER BY t.id,u.id", ["BIGINT", "BIGINT"]),
    ("SELECT id,EXISTS(SELECT 1 FROM u WHERE u.g=t.g AND u.v>t.v) AS matched FROM t ORDER BY id", ["BIGINT", "BOOLEAN"]),
    ("SELECT id,(SELECT MAX(u.v) FROM u WHERE u.g=t.g) AS maximum FROM t ORDER BY id", ["BIGINT", "BIGINT"]),
    ("SELECT id,v IN(SELECT v FROM u),v NOT IN(SELECT v FROM u) FROM t ORDER BY id", ["BIGINT", "BOOLEAN", "BOOLEAN"]),
    ("SELECT v FROM t UNION SELECT v FROM u ORDER BY v NULLS FIRST", ["BIGINT"]),
    ("SELECT v FROM t INTERSECT SELECT v FROM u ORDER BY v NULLS FIRST", ["BIGINT"]),
    ("SELECT v FROM t EXCEPT SELECT v FROM u ORDER BY v NULLS FIRST", ["BIGINT"]),
    ("SELECT id,ROW_NUMBER() OVER(PARTITION BY g ORDER BY id),RANK() OVER(PARTITION BY g ORDER BY v NULLS FIRST) FROM t ORDER BY id", ["BIGINT"] * 3),
    ("SELECT id,SUM(v) OVER(PARTITION BY g ORDER BY id ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) FROM t ORDER BY id", ["BIGINT", "BIGINT"]),
    ("WITH q AS(SELECT g,COUNT(*) AS n FROM t GROUP BY g) SELECT g,n FROM q ORDER BY g NULLS FIRST", ["BIGINT", "BIGINT"]),
    ("WITH RECURSIVE chain(n) AS(SELECT 1 UNION ALL SELECT n+1 FROM chain WHERE n<12) SELECT n FROM chain ORDER BY n", ["BIGINT"]),
    ("SELECT COUNT(*),SUM(v),MIN(v),MAX(v) FROM empty_rows", ["BIGINT"] * 4),
]


def digest(path):
    result = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1048576), b""):
            result.update(block)
    return result.hexdigest()


def literal(value):
    if value is None:
        return "NULL"
    if type(value) is bool:
        return "TRUE" if value else "FALSE"
    if type(value) is int:
        return str(value)
    return "'" + value.replace("'", "''") + "'"


def setup(seed, rows):
    rng = random.Random(seed)
    statements = [
        "CREATE TABLE t(id BIGINT PRIMARY KEY,g BIGINT,v BIGINT,txt TEXT,flag BOOLEAN)",
        "CREATE TABLE u(id BIGINT PRIMARY KEY,g BIGINT,v BIGINT,txt TEXT,flag BOOLEAN)",
        "CREATE TABLE empty_rows(v BIGINT)",
    ]
    for table, count in (("t", rows), ("u", rows // 2)):
        values = []
        for ident in range(count):
            row = (ident, rng.choice((None, 0, 1, 2, 3)), rng.choice((None, -9, -1, 0, 1, 7, 23)),
                   rng.choice((None, "", "é", "商", "quote'", "comma,new\nline")), rng.choice((None, False, True)))
            values.append("(" + ",".join(map(literal, row)) + ")")
        statements.append(f"INSERT INTO {table} VALUES" + ",".join(values))
    return statements


def adapt(rows, kinds):
    result = []
    for row in rows:
        if len(row) != len(kinds):
            raise ValueError("oracle row arity")
        values = []
        for value, kind in zip(row, kinds):
            if value is not None:
                if kind == "BOOLEAN":
                    if type(value) is not int or value not in (0, 1):
                        raise ValueError("SQLite BOOLEAN adaptation outside 0/1")
                    value = bool(value)
                elif kind == "BIGINT":
                    if type(value) is not int:
                        raise ValueError("SQLite left the exact integer subset")
                elif kind == "TEXT" and type(value) is not str:
                    raise ValueError("SQLite left the text subset")
            values.append(value)
        result.append(values)
    return result


def capped_logs():
    resource.setrlimit(resource.RLIMIT_FSIZE, (LOG_LIMIT, LOG_LIMIT))


def one(shell, output, seed, rows, timeout):
    directory = output / f"seed-{seed}"
    directory.mkdir()
    statements = setup(seed, rows)
    database = sqlite3.connect(":memory:")
    for statement in statements:
        database.execute(statement)
    expected = []
    for query, kinds in QUERIES:
        expected.append({"query": query, "types": kinds, "rows": adapt(database.execute(query).fetchall(), kinds)})
    database.close()
    (directory / "expected.json").write_text(json.dumps(expected, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    script = ";\n".join(statements + [query for query, _ in QUERIES]) + ";\n"
    (directory / "input.sql").write_text(script, encoding="utf-8")
    with (directory / "stdout.jsonl").open("xb") as stdout, (directory / "stderr.log").open("xb") as stderr:
        completed = subprocess.run([str(shell), "--json"], input=script.encode("utf-8"), stdout=stdout, stderr=stderr,
                                   timeout=timeout, check=False, preexec_fn=capped_logs)
    if completed.returncode != 0:
        raise ValueError(f"shell failed with {completed.returncode}; evidence: {directory}")
    actual = []
    with (directory / "stdout.jsonl").open(encoding="utf-8") as stream:
        for line in stream:
            if line.strip():
                actual.append(json.loads(line))
    if len(actual) != len(expected):
        raise ValueError(f"result count {len(actual)} != {len(expected)}; evidence: {directory}")
    for index, (got, wanted) in enumerate(zip(actual, expected)):
        if got["format"] != "goossql-json-1" or [column["type"] for column in got["columns"]] != wanted["types"]:
            raise ValueError(f"output type mismatch seed={seed} query={index}: {wanted['query']}")
        # bool is an int subclass in Python; compare canonical JSON as well so
        # integer 0/1 cannot accidentally pass as the required BOOLEAN values.
        if json.dumps(got["rows"], ensure_ascii=False) != json.dumps(wanted["rows"], ensure_ascii=False):
            raise ValueError(f"typed row mismatch seed={seed} query={index}: {wanted['query']}; evidence: {directory}")
    return {"seed": seed, "queries": len(expected), "status": "passed"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--shell", type=Path, default=ROOT / "build/public/goossql")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--seeds", type=int, nargs="+", default=[20261114, 20261115, 20261116, 20261117])
    parser.add_argument("--rows", type=int, default=32)
    parser.add_argument("--timeout", type=int, default=120)
    args = parser.parse_args()
    output = args.output.resolve()
    if ROOT not in output.parents or not 4 <= args.rows <= 128 or not 1 <= args.timeout <= 600:
        parser.error("new output must be in this repo, rows 4..128, timeout 1..600")
    if len(set(args.seeds)) != len(args.seeds):
        parser.error("seed list contains duplicates")
    output.mkdir()
    shell = args.shell.resolve()
    evidence = {"status": "failed", "scope": "public in-memory SQL differential subset; no performance/durability claim",
                "shell_sha256": digest(shell), "harness_sha256": digest(Path(__file__)),
                "registry_sha256": digest(ROOT / "src/contract.registry"), "python": sys.version,
                "sqlite": sqlite3.sqlite_version, "platform": platform.platform(), "rows": args.rows,
                "seed_list": args.seeds, "timeout_seconds": args.timeout, "log_bytes_per_stream": LOG_LIMIT,
                "adaptations": ["SQLite 0/1 BOOLEAN -> bool", "dialect-specific output labels excluded"], "results": []}
    try:
        for seed in args.seeds:
            evidence["results"].append(one(shell, output, seed, args.rows, args.timeout))
        evidence["status"] = "passed"
    finally:
        (output / "evidence.json").write_text(json.dumps(evidence, indent=2) + "\n", encoding="utf-8")
    print(output / "evidence.json")


if __name__ == "__main__":
    main()
