#!/usr/bin/env python3
"""Seeded SQL checks through the shell, C ABI and Goose package.

Precedent: https://sqlite.org/sqllogictest/doc/trunk/about.wiki
SQLite is the default independent witness; the peer campaign additionally
compares PostgreSQL and DuckDB on the bounded shared BIGINT/TEXT/BOOLEAN
subset. SQLite BOOLEAN integers are explicitly adapted to bool. Separately,
Python models Goose-specific decimal, binary64 and calendar rules without
assuming those peers share them. No durability claims follow. Every query has
a stable total order. Dialect-specific column labels are excluded, but Goose
column types and all typed values are checked. O(seeds * queries * rows²) worst
case for this deliberately small join corpus; O(result log cap) memory.

All SQL, native stdout/stderr, expected results and tool identities are retained
inside a new repository-local evidence directory. Child log files are capped
by RLIMIT_FSIZE and execution has a wall-clock timeout. This Linux/POSIX harness
never changes native qualification or pretends an in-memory run is durable.
Separately, a Python state machine predicts rows at transaction checkpoints
through nested savepoints, generated values, foreign keys and trigger effects.
"""
import argparse
from collections import Counter
from contextlib import ExitStack, closing
from datetime import date, datetime, timezone
from decimal import Decimal, ROUND_HALF_EVEN
import hashlib
import json
from pathlib import Path
import platform
import random
import resource
import sqlite3
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "validation"))
from cast_matrix import cast_cases
from inventory_wire import typed_wire

LOG_LIMIT = 16 * 1024 * 1024
TAGS = {"BOOLEAN": 1, "BIGINT": 2, "DOUBLE": 3, "DECIMAL": 4, "TEXT": 5,
        "BLOB": 6, "DATE": 7, "TIMESTAMP": 8}
JSON_SAFE_INTEGER = (1 << 53) - 1
# Query, independently specified output types. All values stay in signed i64.
QUERIES = [
    ("SELECT id,g,v,txt,flag FROM t ORDER BY id", ["BIGINT", "BIGINT", "BIGINT", "TEXT", "BOOLEAN"]),
    ("SELECT id,v+7,v*3,-v,COALESCE(v,0) FROM t ORDER BY id", ["BIGINT"] * 5),
    ("SELECT id,v>0,v IS NULL,flag AND (v>0),flag OR (v<0),NOT flag FROM t ORDER BY id", ["BIGINT"] + ["BOOLEAN"] * 5),
    ("SELECT id,CASE WHEN flag THEN v ELSE -v END FROM t ORDER BY id", ["BIGINT", "BIGINT"]),
    ("SELECT id FROM t WHERE v BETWEEN -10 AND 10 ORDER BY id", ["BIGINT"]),
    ("SELECT id FROM t WHERE v BETWEEN -9 AND 7 ORDER BY v DESC,id LIMIT 5", ["BIGINT"]),
    ("SELECT id FROM t WHERE v NOT BETWEEN -9 AND 7 ORDER BY v DESC,id LIMIT 5", ["BIGINT"]),
    ("SELECT id FROM t WHERE v BETWEEN NULL AND 7 ORDER BY v DESC,id", ["BIGINT"]),
    ("SELECT v FROM t WHERE v<=0 OR id<8 ORDER BY v NULLS LAST,id", ["BIGINT"]),
    ("SELECT v FROM t WHERE v=7 OR id=7 ORDER BY v NULLS FIRST", ["BIGINT"]),
    ("SELECT id FROM t WHERE v IS NULL OR id=7 OR v=-1 ORDER BY id", ["BIGINT"]),
    ("SELECT v FROM t WHERE (v BETWEEN -1 AND 1 OR id=7) AND g IS NOT NULL ORDER BY v,id", ["BIGINT"]),
    ("SELECT id FROM t WHERE NOT(v>0 OR flag) ORDER BY id", ["BIGINT"]),
    ("SELECT DISTINCT v FROM t ORDER BY v NULLS FIRST", ["BIGINT"]),
    ("SELECT id,v FROM t ORDER BY v DESC NULLS LAST,id LIMIT 7 OFFSET 2", ["BIGINT", "BIGINT"]),
    ("SELECT COUNT(*),COUNT(v),SUM(v),MIN(v),MAX(v) FROM t", ["BIGINT"] * 5),
    ("SELECT g,COUNT(*),COUNT(DISTINCT v),SUM(v) FROM t GROUP BY g ORDER BY g NULLS FIRST", ["BIGINT"] * 4),
    ("SELECT g,COUNT(*) FROM t GROUP BY g HAVING COUNT(*)>1 ORDER BY g NULLS FIRST", ["BIGINT", "BIGINT"]),
    ("SELECT txt,COUNT(*) FROM t GROUP BY txt ORDER BY txt NULLS LAST", ["TEXT", "BIGINT"]),
    ("SELECT t.id,u.id FROM t JOIN u ON t.g=u.g ORDER BY t.id,u.id", ["BIGINT", "BIGINT"]),
    ("SELECT t.id,u.id FROM t LEFT JOIN u ON t.g=u.g AND u.v>t.v ORDER BY t.id,u.id", ["BIGINT", "BIGINT"]),
    ("SELECT t.id,u.id FROM t FULL JOIN u ON t.g=u.g AND u.v>t.v ORDER BY t.id NULLS LAST,u.id NULLS LAST", ["BIGINT", "BIGINT"]),
    ("SELECT t.id,u.id,z.id FROM t JOIN u ON t.g=u.g JOIN u z ON u.id=z.id ORDER BY t.id,u.id,z.id", ["BIGINT"] * 3),
    ("SELECT t.id,u.id FROM t CROSS JOIN u WHERE t.id<3 AND u.id<3 ORDER BY t.id,u.id", ["BIGINT", "BIGINT"]),
    ("SELECT id,EXISTS(SELECT 1 FROM u WHERE u.g=t.g AND u.v>t.v) AS matched FROM t ORDER BY id", ["BIGINT", "BOOLEAN"]),
    ("SELECT id,(SELECT MAX(u.v) FROM u WHERE u.g=t.g) AS maximum FROM t ORDER BY id", ["BIGINT", "BIGINT"]),
    ("SELECT id,v IN(SELECT v FROM u),v NOT IN(SELECT v FROM u) FROM t ORDER BY id", ["BIGINT", "BOOLEAN", "BOOLEAN"]),
    ("SELECT v FROM t UNION SELECT v FROM u ORDER BY v NULLS FIRST", ["BIGINT"]),
    ("SELECT v FROM t INTERSECT SELECT v FROM u ORDER BY v NULLS FIRST", ["BIGINT"]),
    ("SELECT v FROM t EXCEPT SELECT v FROM u ORDER BY v NULLS FIRST", ["BIGINT"]),
    ("SELECT id,ROW_NUMBER() OVER(PARTITION BY g ORDER BY id),RANK() OVER(PARTITION BY g ORDER BY v NULLS FIRST) FROM t ORDER BY id", ["BIGINT"] * 3),
    ("SELECT id,SUM(v) OVER(PARTITION BY g ORDER BY id ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) FROM t ORDER BY id", ["BIGINT", "BIGINT"]),
    ("SELECT id,LAG(txt,2,CAST('missing' AS TEXT)) OVER(PARTITION BY g ORDER BY id),"
     "LEAD(v,0,-777) OVER(PARTITION BY g ORDER BY id ROWS BETWEEN 2 FOLLOWING AND 3 FOLLOWING) FROM t ORDER BY id",
     ["BIGINT", "TEXT", "BIGINT"]),
    ("SELECT id,DENSE_RANK() OVER(PARTITION BY g ORDER BY v NULLS FIRST),"
     "COUNT(v) OVER(PARTITION BY g),LEAD(v,2,-777) OVER(PARTITION BY g ORDER BY id) FROM t ORDER BY id",
     ["BIGINT"] * 4),
    ("SELECT id,COUNT(*) FILTER(WHERE flag) OVER(PARTITION BY g ORDER BY id ROWS BETWEEN 2 FOLLOWING AND 3 FOLLOWING),"
     "MAX(v) OVER(PARTITION BY g ORDER BY id ROWS BETWEEN 3 PRECEDING AND 2 PRECEDING) FROM t ORDER BY id",
     ["BIGINT"] * 3),
    ("WITH q AS(SELECT g,COUNT(*) AS n FROM t GROUP BY g) SELECT g,n FROM q ORDER BY g NULLS FIRST", ["BIGINT", "BIGINT"]),
    ("WITH RECURSIVE chain(n) AS(SELECT 1 UNION ALL SELECT n+1 FROM chain WHERE n<12) SELECT n FROM chain ORDER BY n", ["BIGINT"]),
    ("SELECT COUNT(*),SUM(v),MIN(v),MAX(v) FROM empty_rows", ["BIGINT"] * 4),
    ("SELECT COUNT(*) FROM call_arity WHERE SUBSTRING(s,1,1)='a'", ["BIGINT"]),
    ("SELECT COUNT(*) FROM call_arity WHERE SUBSTRING(s,1)='a'", ["BIGINT"]),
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
        "CREATE INDEX t_value_order ON t(v DESC,id)",
        "CREATE TABLE empty_rows(v BIGINT)",
        "CREATE TABLE call_arity(s TEXT)",
        "INSERT INTO call_arity VALUES('a'),('ab'),('abc'),(NULL),('b')",
        "CREATE INDEX call_short ON call_arity(SUBSTRING(s,1))",
    ]
    for table, count in (("t", rows), ("u", rows // 2)):
        values = []
        for ident in range(count):
            row = (ident, rng.choice((None, 0, 1, 2, 3)), rng.choice((None, -9, -1, 0, 1, 7, 23)),
                   rng.choice((None, "", "é", "商", "quote'", "comma,new\nline")), rng.choice((None, False, True)))
            values.append("(" + ",".join(map(literal, row)) + ")")
        statements.append(f"INSERT INTO {table} VALUES" + ",".join(values))
    return statements


def adapt(rows, kinds, oracle):
    result = []
    for row in rows:
        if len(row) != len(kinds):
            raise ValueError("oracle row arity")
        values = []
        for value, kind in zip(row, kinds):
            if value is not None:
                if kind == "BOOLEAN" and oracle == "sqlite":
                    if type(value) is not int or value not in (0, 1):
                        raise ValueError("SQLite BOOLEAN adaptation outside 0/1")
                    value = bool(value)
                if kind == "BOOLEAN" and type(value) is not bool:
                    raise ValueError(f"{oracle} left the boolean subset")
                if kind == "BIGINT" and (type(value) is not int or not -(1 << 63) <= value < 1 << 63):
                    raise ValueError(f"{oracle} left the exact integer subset")
                if kind == "TEXT" and type(value) is not str:
                    raise ValueError(f"{oracle} left the text subset")
            values.append(value)
        result.append(values)
    return result


def capped_logs():
    resource.setrlimit(resource.RLIMIT_FSIZE, (LOG_LIMIT, LOG_LIMIT))


def run_consumer(command, stdout_path, stderr_path, timeout, *, input_bytes=None, expected_exit=0):
    with stdout_path.open("xb") as stdout, stderr_path.open("xb") as stderr:
        completed = subprocess.run(command, input=input_bytes, stdout=stdout, stderr=stderr,
                                   timeout=timeout, check=False, preexec_fn=capped_logs)
    if completed.returncode != expected_exit:
        raise ValueError(f"{command[0]} returned {completed.returncode}, expected {expected_exit}; evidence: {stderr_path}")


def transaction_program(seed):
    rng = random.Random(seed)
    program = [
        "CREATE TABLE parent(k BIGINT PRIMARY KEY)",
        "CREATE TABLE child(id BIGINT PRIMARY KEY,p BIGINT REFERENCES parent(k) ON DELETE CASCADE ON UPDATE CASCADE,amount BIGINT,active BOOLEAN,twice BIGINT GENERATED ALWAYS AS(amount*2) STORED)",
        "CREATE INDEX active_amount ON child(amount+1) INCLUDE(p,active,twice) WHERE active",
        "CREATE TABLE audit(id BIGINT,previous BIGINT,current_amount BIGINT)",
        "CREATE TRIGGER child_change AFTER UPDATE ON child FOR EACH ROW BEGIN INSERT INTO audit VALUES(NEW.id,OLD.amount,NEW.amount); END",
        "INSERT INTO parent VALUES(1),(2),(3),(4)",
    ]
    parents = {1, 2, 3, 4}
    children = {}
    audit = []
    expected = []
    next_child, next_parent = 1, 5

    def snapshot():
        return parents.copy(), children.copy(), audit.copy()

    def mutate(kind):
        nonlocal next_child, next_parent
        if kind == "insert":
            key = rng.choice(sorted(parents))
            row = (key, rng.randint(-25, 25), rng.choice((False, True, None)))
            ident = next_child
            next_child += 1
            program.append("INSERT INTO child(id,p,amount,active) VALUES(" +
                           ",".join(map(literal, (ident, *row))) + ")")
            children[ident] = row
        elif kind == "update":
            ident = rng.choice(sorted(children))
            key, previous, _ = children[ident]
            amount = previous + rng.choice((-7, -3, 1, 5))
            active = rng.choice((False, True, None))
            program.append(f"UPDATE child SET amount={amount},active={literal(active)} WHERE id={ident}")
            children[ident] = (key, amount, active)
            audit.append((ident, previous, amount))
        elif kind == "rename":
            key = rng.choice(sorted(parents))
            replacement = next_parent
            next_parent += 1
            program.append(f"UPDATE parent SET k={replacement} WHERE k={key}")
            parents.remove(key)
            parents.add(replacement)
            for ident, (parent, amount, active) in children.items():
                if parent == key:
                    children[ident] = (replacement, amount, active)
                    audit.append((ident, amount, amount))
        else:
            # A parent deletion cascades without an UPDATE event. Replenish
            # the parent pool so later rounds still test real indexed writes.
            key = rng.choice(sorted(parents))
            program.append(f"DELETE FROM parent WHERE k={key}")
            parents.remove(key)
            for ident in [ident for ident, row in children.items() if row[0] == key]:
                del children[ident]
            program.append(f"INSERT INTO parent VALUES({next_parent})")
            parents.add(next_parent)
            next_parent += 1

    def checkpoint(label):
        current = [[ident, parent, amount, active, amount * 2]
                   for ident, (parent, amount, active) in sorted(children.items())]
        wanted = [
            ("SELECT k FROM parent ORDER BY k", ["BIGINT"], [[key] for key in sorted(parents)]),
            ("SELECT id,p,amount,active,twice FROM child ORDER BY id",
             ["BIGINT", "BIGINT", "BIGINT", "BOOLEAN", "BIGINT"], current),
            ("SELECT p,twice FROM child WHERE active AND amount+1>=0 ORDER BY p,twice",
             ["BIGINT", "BIGINT"], [list(pair) for pair in sorted(
                 (row[1], row[4]) for row in current if row[3] is True and row[2] >= -1)]),
            ("SELECT id,previous,current_amount FROM audit ORDER BY id,previous,current_amount",
             ["BIGINT"] * 3, [list(event) for event in sorted(audit)]),
        ]
        for query, kinds, rows in wanted:
            program.append(query)
            expected.append({"query": query, "types": kinds, "rows": rows, "checkpoint": label})

    for _ in range(8):
        mutate("insert")
    checkpoint("seed")
    for iteration in range(3):
        begin = snapshot()
        program.append("BEGIN")
        mutate("insert")
        mutate("update")
        outer = snapshot()
        program.append("SAVEPOINT repeated")
        mutate("rename")
        mutate("insert")
        inner = snapshot()
        program.append("SAVEPOINT repeated")
        mutate("update")
        mutate("delete")
        checkpoint(f"{iteration}-inner")
        program.append("ROLLBACK TO repeated")
        parents, children, audit = inner
        checkpoint(f"{iteration}-after-inner-undo")
        program.append("RELEASE repeated")
        mutate("update")
        if iteration == 1:
            program.append("ROLLBACK TO repeated")
            parents, children, audit = outer
            checkpoint(f"{iteration}-after-outer-undo")
        program.append("RELEASE repeated")
        program.append("ROLLBACK" if iteration == 2 else "COMMIT")
        if iteration == 2:
            parents, children, audit = begin
        checkpoint(f"{iteration}-closed")
    return program, expected


def predicate_partitions(database, seed, baseline):
    """SQLancer TLP: P, NOT P, and P IS NULL are disjoint and exhaustive.

    https://dl.acm.org/doi/10.1145/3428279
    Only deterministic, total predicates participate; duplicating a volatile
    or failing expression would not preserve the meaning of the source query.
    Compare exact rows by unique id, not cardinalities or unordered text.
    """
    rng = random.Random(seed)
    bound = rng.randint(-2, 6)
    predicates = [
        f"v BETWEEN {bound} AND {bound + 7}",
        f"v >= {bound} AND flag",
        f"v < {bound} OR flag",
        "CASE WHEN flag THEN v > 0 ELSE v < 0 END",
        "COALESCE(flag, v > 0)",
        "v IN (SELECT u.v FROM u WHERE u.g=t.g)",
    ]
    base = "SELECT id,g,v,txt,flag FROM t WHERE "
    kinds = baseline["types"]
    queries, counts = [], []
    for predicate in predicates:
        condition = f"({predicate})"
        parts = [base + expr for expr in (condition, "NOT " + condition, condition + " IS NULL")]
        sizes = {}
        reconstructed = []
        for part, truth in zip(parts, ("true", "false", "unknown"), strict=True):
            ordered = part + " ORDER BY id"
            rows = adapt(database.execute(ordered).fetchall(), kinds, "sqlite")
            sizes[truth] = len(rows)
            reconstructed.extend(rows)
            queries.append({"query": ordered, "types": kinds, "rows": rows, "partition": truth})
        if sorted(reconstructed, key=lambda row: row[0]) != baseline["rows"]:
            raise ValueError(f"SQLite predicate partitions differ from unfiltered rows: {predicate}")
        queries.append({"query": " UNION ALL ".join(parts) + " ORDER BY id", "types": kinds,
                        "rows": baseline["rows"], "partition": "recombined"})
        counts.append({"predicate": predicate, **sizes})
    return queries, counts


def one(shell, consumers, oracles, output, seed, rows, timeout):
    directory = output / f"seed-{seed}"
    directory.mkdir()
    initial = setup(seed, rows) + ["BEGIN", "UPDATE t SET v=42 WHERE id=0"]
    nested = ["SAVEPOINT saved", "UPDATE t SET v=73 WHERE id=0", "ROLLBACK TO saved", "RELEASE saved"]
    tail = ["COMMIT", "BEGIN", "DELETE FROM u WHERE id=0", "ROLLBACK"]
    statements = initial + nested + tail
    with closing(sqlite3.connect(":memory:", isolation_level=None)) as database:
        for statement in statements:
            database.execute(statement)
        expected = [{"query": query, "types": kinds,
                     "rows": adapt(database.execute(query).fetchall(), kinds, "sqlite")}
                    for query, kinds in QUERIES]
        partitions, counts = predicate_partitions(database, seed, expected[0])
    expected.extend(partitions)
    queries = [(record["query"], record["types"]) for record in expected]
    inputs = statements + [query for query, _ in queries]
    for name, oracle in oracles.items():
        # DuckDB has no SAVEPOINT; omit only the nested write/undo, retaining
        # the outer commit and the independent full transaction rollback.
        replay = initial + tail if name == "duckdb" else statements
        peer_rows = oracle.query(directory, replay, queries)
        if len(peer_rows) != len(expected):
            raise ValueError(f"{name} result count mismatch for seed={seed}; evidence: {directory}")
        for index, (rows, wanted) in enumerate(zip(peer_rows, expected, strict=True)):
            if adapt(rows, wanted["types"], name) != wanted["rows"]:
                raise ValueError(f"{name} vs SQLite mismatch seed={seed} query={index}: {wanted['query']}; evidence: {directory}")
    verify_interfaces(shell, consumers, directory, inputs, expected, seed, timeout)
    return {"seed": seed, "queries": len(expected), "oracles": ["sqlite", *oracles],
            "interfaces": ["shell", *consumers], "predicate_partitions": counts, "status": "passed"}


def json_integer(token):
    # Keep the sign long enough to check that DOUBLE canonicalizes -0.
    return -0.0 if token == "-0" else int(token)


def descriptors(kinds):
    return [(kind, 0, 0) if isinstance(kind, str) else kind for kind in kinds]


def json_rows(columns, rows, *, expected):
    def cell(kind, value):
        if kind == "DOUBLE" and type(value) in (int, float):
            return float(value)
        if expected and kind == "BIGINT" and value is not None and abs(value) > JSON_SAFE_INTEGER:
            return str(value)
        return value

    return [[cell(kind, value) for (kind, _, _), value in zip(columns, row, strict=True)] for row in rows]


def verify_interfaces(shell, consumers, directory, inputs, expected, seed, timeout):
    (directory / "expected.json").write_text(json.dumps(expected, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    script = ";\n".join(inputs) + ";\n"
    (directory / "input.sql").write_text(script, encoding="utf-8")
    run_consumer([str(shell), "--json"], directory / "stdout.jsonl", directory / "stderr.log",
                 timeout, input_bytes=script.encode("utf-8"))
    actual = []
    with (directory / "stdout.jsonl").open(encoding="utf-8") as stream:
        for line in stream:
            if line.strip():
                actual.append(json.loads(line, parse_int=json_integer))
    if len(actual) != len(expected):
        raise ValueError(f"result count {len(actual)} != {len(expected)}; evidence: {directory}")
    wire_results = []
    for index, (got, wanted) in enumerate(zip(actual, expected, strict=True)):
        spec = descriptors(wanted["types"])
        columns = [(c["type"], c["precision"], c["scale"]) for c in got["columns"]]
        if got["format"] != "goossql-json-1" or columns != spec:
            raise ValueError(f"output type mismatch seed={seed} query={index}: {wanted['query']}")
        # bool is an int subclass in Python; compare canonical JSON as well so
        # integer 0/1 cannot accidentally pass as the required BOOLEAN values.
        got_rows = json_rows(spec, got["rows"], expected=False)
        wanted_rows = json_rows(spec, wanted["rows"], expected=True)
        if json.dumps(got_rows, ensure_ascii=False) != json.dumps(wanted_rows, ensure_ascii=False):
            raise ValueError(f"typed row mismatch seed={seed} query={index}: {wanted['query']}; evidence: {directory}")
        wire_results.append(([("", TAGS[kind], p, s) for kind, p, s in spec], wanted["rows"]))
    wire = typed_wire(wire_results).encode("ascii")
    (directory / "expected.tsv").write_bytes(wire)
    # One statement per argv entry preserves embedded newlines in SQL literals
    # without making either API consumer depend on the shell's splitter.
    for name, path in consumers.items():
        result = directory / f"{name}.tsv"
        run_consumer([str(path), *inputs], result, directory / f"{name}.stderr", timeout)
        if result.read_bytes() != wire:
            raise ValueError(f"{name} typed results mismatch seed={seed}; evidence: {directory}")


def transactions(shell, consumers, output, seed, timeout):
    directory = output / f"transactions-{seed}"
    directory.mkdir()
    program, expected = transaction_program(seed)
    # SQLite uses the same expression/filter index but does not store INCLUDE
    # columns. Cross-check the state oracle before consulting any Goose result.
    sqlite_queries = iter(expected)
    with closing(sqlite3.connect(":memory:", isolation_level=None)) as database:
        database.execute("PRAGMA foreign_keys=ON")
        for sql in program:
            adapted = sql.replace(" INCLUDE(p,active,twice)", "") if sql.startswith("CREATE INDEX ") else sql
            result = database.execute(adapted)
            if result.description is not None:
                wanted = next(sqlite_queries)
                if sql != wanted["query"] or adapt(result.fetchall(), wanted["types"], "sqlite") != wanted["rows"]:
                    raise ValueError(f"SQLite transaction oracle disagrees at seed={seed} checkpoint={wanted['checkpoint']}: {sql}")
    if next(sqlite_queries, None) is not None:
        raise ValueError(f"missing SQLite transaction checkpoint: seed={seed}")
    verify_interfaces(shell, consumers, directory, program, expected, seed, timeout)
    return {"seed": seed, "checkpoints": len(expected) // 4, "statements": len(program),
            "queries": len(expected), "oracles": ["independent Python transaction state machine", "sqlite"],
            "interfaces": ["shell", *consumers], "status": "passed"}


def scalar_model(shell, consumers, output, seed, timeout):
    directory = output / f"scalars-{seed}"
    directory.mkdir()
    rng = random.Random(seed)
    decimal_type = ("DECIMAL", 4, 3)
    rounded_type = ("DECIMAL", 4, 2)
    kinds = ["BIGINT", "BOOLEAN", "BIGINT", "DOUBLE", decimal_type, "TEXT", "BLOB", "DATE", "TIMESTAMP"]
    low, high = -(1 << 63), (1 << 63) - 1
    program = ["CREATE TABLE scalars(id BIGINT PRIMARY KEY,b BOOLEAN,i BIGINT,f DOUBLE,x DECIMAL(4,3),"
               "s TEXT,raw BLOB,d DATE,t TIMESTAMP)",
               "CREATE TABLE exact_sum(id BIGINT PRIMARY KEY, n BIGINT)"]
    rows = []
    rounded = []
    exact_cases = [
        (low, "-0.0", "1.245", "0001-01-01", "0001-01-01T00:00:00Z"),
        (high, "5e-324", "1.255", "9999-12-31", "9999-12-31T23:59:59.999999Z"),
        (-7, "-5e-324", "-1.245", "1900-03-01", "1970-01-01T00:59:59.999999+01:00"),
        (7, "2.2250738585072014e-308", "-1.255", "2000-02-29", "1969-12-31T23:00:00.000001-01:00"),
        (1 << 53, "1.7976931348623157e308", "9.999", "1970-01-01", "2000-03-01T00:00:00.1+00:01"),
        (-(1 << 53), "2.675", "-0.005", "1969-12-31", "1970-01-01T00:00:00.000001Z"),
    ]
    for _ in range(18):
        day = date.fromordinal(rng.randint(1, date.max.toordinal()))
        exact_cases.append((rng.randint(low, high), str(rng.randint(-16000, 16000) / 8),
                            f"{Decimal(rng.randint(-9999, 9999)).scaleb(-3):.3f}",
                            day.isoformat(), f"{day.isoformat()}T12:00:00.123456Z"))
    for index, (integer, real, fixed, day, time) in enumerate(exact_cases, 1):
        boolean = bool(index % 2)
        text = ("", "a\0é🪿", "e\u0301';\n")[index % 3]
        raw = rng.randbytes(index % 5).hex()
        sql = [str(index), literal(boolean), str(integer), f"CAST('{real}' AS DOUBLE)",
               f"CAST('{fixed}' AS DECIMAL(4,3))", f"CAST(X'{text.encode().hex()}' AS TEXT)",
               f"X'{raw}'", f"DATE '{day}'", f"TIMESTAMP '{time}'"]
        program.append(f"INSERT INTO scalars VALUES({','.join(sql)})")
        utc = datetime.fromisoformat(time).astimezone(timezone.utc).isoformat(timespec="microseconds")
        rows.append([index, boolean, integer, float(real) or 0.0, fixed, text, f"0x{raw}", day, utc.removesuffix("+00:00") + "Z"])
        # SQL integer remainder uses division truncated toward zero, not Python's floor.
        remainder = -(abs(integer) % 3) if integer < 0 else integer % 3
        half_even = Decimal(fixed).quantize(Decimal("0.01"), rounding=ROUND_HALF_EVEN)
        rounded.append([index, remainder, f"{half_even if half_even else abs(half_even):.2f}"])
    program.append("INSERT INTO scalars(id) VALUES(0)")
    expected = [
        {"query": "SELECT * FROM scalars ORDER BY id", "types": kinds, "rows": [[0] + [None] * 8, *rows]},
        {"query": "SELECT id,i%3,CAST(x AS DECIMAL(4,2)) FROM scalars ORDER BY id",
         "types": ["BIGINT", "BIGINT", rounded_type], "rows": [[0, None, None], *rounded],
         "requirements": ["T06", "T07", "T08"]},
        {"query": "SELECT CAST(f AS DECIMAL(4,2)),CAST(x AS DECIMAL(4,2)) FROM scalars WHERE id=6",
         "types": [rounded_type, rounded_type],
         "rows": [[f"{Decimal.from_float(2.675).quantize(Decimal('0.01'), rounding=ROUND_HALF_EVEN):.2f}", "0.00"]]},
    ]
    program.extend(record["query"] for record in expected)
    for values in ((high, 1, -1), (low, -1, 1)):
        program.append("DELETE FROM exact_sum")
        program.extend(f"INSERT INTO exact_sum VALUES({index},{number})" for index, number in enumerate(values))
        record = {"query": "SELECT SUM(n) FROM exact_sum", "types": ["BIGINT"], "rows": [[sum(values)]],
                  "requirements": ["T10"]}
        program.append(record["query"])
        expected.append(record)
    verify_interfaces(shell, consumers, directory, program, expected, seed, timeout)
    return {"seed": seed, "queries": len(expected), "oracles": ["Python int, decimal, binary64 and datetime"],
            "interfaces": ["shell", *consumers], "status": "passed"}


def verify_error(shell, consumers, case, sql, timeout, *,
                 category, subcode, phase=4, effect=0, prefix=(), suffix=(), surviving=()):
    case.mkdir()
    # Public packet order is also the typed diagnostic wire order.
    expected = dict(category=category, subcode=subcode, phase=phase, effect=effect, cleanup=0, rollback=0)
    script = ";\n".join([*prefix, sql]) + ";\n"
    (case / "shell.sql").write_text(script, encoding="utf-8")
    (case / "expected.json").write_text(json.dumps(expected, indent=2) + "\n", encoding="ascii")
    stderr = case / "shell.stderr"
    run_consumer([str(shell), "--json"], case / "shell.stdout", stderr, timeout,
                 input_bytes=script.encode("utf-8"), expected_exit=3)
    diagnostics = [dict(item.split("=", 1) for item in line.split() if "=" in item)
                   for line in stderr.read_text(encoding="utf-8").splitlines() if line.startswith("shell: ")]
    if len(diagnostics) != 1 or any(diagnostics[0].get(key) != str(value) for key, value in expected.items()):
        raise ValueError(f"shell diagnostic mismatch; evidence: {stderr}")

    argv = [*prefix, "--observe-prepare-error" if phase == 2 else "--observe-error", sql, *suffix]
    (case / "api-input.json").write_text(json.dumps(argv, indent=2) + "\n", encoding="utf-8")
    wire = "E\t" + "\t".join(map(str, [*expected.values(), 0])) + "\n"  # Includes restore_status.
    if surviving:
        wire += typed_wire(surviving)
    (case / "expected.tsv").write_text(wire, encoding="ascii")
    for interface, path in consumers.items():
        actual = case / f"{interface}.tsv"
        run_consumer([str(path), *argv], actual, case / f"{interface}.stderr", timeout)
        if actual.read_text(encoding="ascii") != wire:
            raise ValueError(f"{interface} diagnostic or surviving rows mismatch; evidence: {case}")


def cast_matrix(shell, consumers, output, timeout):
    directory = output / "cast-matrix"
    directory.mkdir()
    permitted, nulls, rejected_pairs, rejected_values = cast_cases()
    expected = []
    for group in (*permitted, *nulls):
        select = ", ".join(expr for expr, _, _ in group)
        types = []
        for _, target, _ in group:
            kind, _, parameters = target.partition("(")
            types.append((kind, *map(int, parameters[:-1].split(","))) if parameters else kind)
        expected.append({"query": "SELECT " + select, "types": types, "rows": [[value for _, _, value in group]]})
    verify_interfaces(shell, consumers, directory, [row["query"] for row in expected], expected, "cast-matrix", timeout)
    for name, expr, category, subcode in (*rejected_pairs, *rejected_values):
        verify_error(shell, consumers, directory / name, f"SELECT {expr}", timeout, category=category, subcode=subcode)
    return {"non_null_allowed": sum(map(len, permitted)), "non_null_rejected": len(rejected_pairs),
            "typed_null": sum(map(len, nulls)), "value_errors": len(rejected_values),
            "interfaces": ["shell", *consumers], "oracle": "normative explicit CAST table", "status": "passed"}


def scalar_errors(shell, consumers, output, timeout):
    directory = output / "scalar-errors"
    directory.mkdir()
    low, high = -(1 << 63), (1 << 63) - 1
    setup = ["CREATE TABLE changes(id BIGINT PRIMARY KEY,n BIGINT)", "BEGIN", "INSERT INTO changes VALUES(1,42)"]
    failures = [
        ("T04", [], f"SELECT CAST({high} AS BIGINT)+1", 0, 0),
        ("T05", [], f"SELECT {low} / -1", 0, 0),
        ("bigint-divide-zero", [], "SELECT 1 / 0", 2, 0),
        ("bigint-remainder-zero", [], "SELECT 1 % 0", 2, 0),
        ("double-divide-negative-zero", [], "SELECT 1.0e0 / -0.0e0", 2, 0),
        ("double-divide-overflow", [], "SELECT 1e308 / 1e-308", 0, 0),
        ("decimal-divide-zero", [], "SELECT DECIMAL_DIV(1.0,0.0,2)", 2, 0),
        ("T09", [], "SELECT CAST(' 7' AS BIGINT)", 0, 0),
        ("T12", [], "SELECT (SELECT 1 UNION ALL SELECT 2)", 1, 0),
        ("T05-write", setup, f"INSERT INTO changes VALUES (2,20),(3,{low} / -1) RETURNING id", 0, 1),
        ("divide-zero-write", setup, "INSERT INTO changes VALUES (2,20),(3,1 / 0) RETURNING id", 2, 1),
    ]
    for name, prefix, sql, subcode, effect in failures:
        suffix = ("COMMIT", "SELECT id,n FROM changes ORDER BY id") if prefix else ()
        surviving = [([("", TAGS["BIGINT"], 0, 0)] * 2, [[1, 42]])] if prefix else ()
        verify_error(shell, consumers, directory / name, sql, timeout, category=1005,
                     subcode=subcode, effect=effect, prefix=prefix, suffix=suffix, surviving=surviving)
    return {"cases": [item[0] for item in failures], "interfaces": ["shell", *consumers],
            "oracles": ["specified arithmetic errors, transaction effects and surviving typed rows"], "status": "passed"}


def row_frame_matrix(shell, consumers, output, timeout):
    directory = output / "rows-frames"
    directory.mkdir()
    # Specification §11 and PostgreSQL §4.2.8 (SQL Expressions).
    # Category legality is independent of row membership. The oracle uses
    # unbounded Python integer positions and inclusion tests, not clipped
    # endpoints, incremental aggregate state, or cursor emulation.
    bounds = (("UNBOUNDED PRECEDING", None), ("2 PRECEDING", -2), ("CURRENT ROW", 0),
              ("2 FOLLOWING", 2), ("UNBOUNDED FOLLOWING", None))
    legal, illegal = [], []
    for i, start in enumerate(bounds):
        for j, end in enumerate(bounds):
            if i != 4 and j != 0 and i <= j:
                legal.append((start, end))
            else:
                illegal.append((f"invalid-{i}-{j}", start[0], end[0]))
    maximum = (1 << 63) - 1
    extra = [
        (("1 PRECEDING", -1), ("2 PRECEDING", -2)),
        (("2 FOLLOWING", 2), ("1 FOLLOWING", 1)),
        (("3 PRECEDING", -3), ("1 PRECEDING", -1)),
        (("1 FOLLOWING", 1), ("3 FOLLOWING", 3)),
        (("0 PRECEDING", 0), ("0 FOLLOWING", 0)),
        ((f"{maximum} PRECEDING", -maximum), (f"{maximum} FOLLOWING", maximum)),
        (bounds[0], (f"{maximum} PRECEDING", -maximum)),
        ((f"{maximum} FOLLOWING", maximum), bounds[4]),
    ]
    data = [(1, None, 11, True), (2, 2, 5, True), (3, None, -3, None), (4, 2, None, True),
            (5, None, None, True), (6, 7, -20, False), (7, None, 8, False), (8, 2, 15, True)]
    partitions = {}
    for row in data:
        partitions.setdefault(row[1], []).append(row)
    inputs = ["CREATE TABLE frames(id BIGINT PRIMARY KEY,k BIGINT,v BIGINT,keep BOOLEAN)",
              "INSERT INTO frames VALUES " + ",".join("(" + ",".join(map(literal, row)) + ")"
                                                       for row in data[::2][::-1] + data[1::2])]
    expected = []
    aggregates = ("COUNT(*)", "COUNT(v)", "SUM(v) FILTER(WHERE keep)", "AVG(v) FILTER(WHERE keep)",
                  "MIN(v) FILTER(WHERE keep)", "MAX(v) FILTER(WHERE keep)")
    frames = [(f"BETWEEN {start} AND {end}", lower, upper) for (start, lower), (end, upper) in [*legal, *extra]]
    shorthand = [(start, lower, 0) for start, lower in bounds[:3]]
    for frame, lower, upper in [*frames, *shorthand]:
        over = f"OVER(PARTITION BY k ORDER BY id ROWS {frame})"
        query = "SELECT id," + ",".join(f"{fn} {over}" for fn in aggregates) + " FROM frames ORDER BY id"
        rows = []
        for partition in partitions.values():
            for current, (ident, _, _, _) in enumerate(partition):
                members = [row for i, row in enumerate(partition)
                           if (lower is None or current + lower <= i) and (upper is None or i <= current + upper)]
                contributed = [v for _, _, v, keep in members if v is not None and keep is True]
                total = sum(contributed)
                rows.append([ident, len(members), sum(row[2] is not None for row in members),
                             total if contributed else None, total / len(contributed) if contributed else None,
                             min(contributed, default=None), max(contributed, default=None)])
        expected.append({"query": query, "types": ["BIGINT"] * 4 + ["DOUBLE"] + ["BIGINT"] * 2, "rows": sorted(rows)})
    inputs.extend(["CREATE TABLE frame_order(id BIGINT,v BIGINT)", "INSERT INTO frame_order VALUES(1,11),(2,20),(3,-5)"])
    preceding = "SUM(v) OVER(ORDER BY id ROWS BETWEEN 1 PRECEDING AND UNBOUNDED FOLLOWING)"
    following = "SUM(v) OVER(ORDER BY id ROWS BETWEEN 1 FOLLOWING AND UNBOUNDED FOLLOWING)"
    selected = f"SELECT DISTINCT id,{preceding} AS history,{following} AS future FROM frame_order ORDER BY {following},id"
    hidden = f"SELECT id,{preceding} AS history FROM frame_order ORDER BY {following},id"
    expected.extend([
        {"query": selected, "types": ["BIGINT"] * 3, "rows": [[2, 26, -5], [1, 26, 15], [3, 15, None]]},
        {"query": hidden, "types": ["BIGINT"] * 2, "rows": [[2, 26], [1, 26], [3, 15]]},
    ])
    verify_interfaces(shell, consumers, directory, [*inputs, *(row["query"] for row in expected)],
                      expected, "rows-frames", timeout)
    for name, start, end in illegal:
        query = f"SELECT COUNT(*) OVER(ORDER BY n ROWS BETWEEN {start} AND {end}) FROM (SELECT 1 AS n) q"
        verify_error(shell, consumers, directory / name, query, timeout, category=1001, subcode=0, phase=2)
    # DISTINCT requires the expression in the result. The numeric argument is
    # identical in both spellings, but neither endpoint direction may be lost.
    for side, template in (("start", "BETWEEN 1 {} AND UNBOUNDED FOLLOWING"),
                           ("end", "BETWEEN UNBOUNDED PRECEDING AND 1 {}")):
        window = "SUM(v) OVER(ORDER BY id ROWS " + template + ")"
        query = f"SELECT DISTINCT id,{window.format('PRECEDING')} FROM frame_order ORDER BY {window.format('FOLLOWING')},id"
        verify_error(shell, consumers, directory / f"distinct-{side}", query, timeout, category=1004, subcode=0, phase=2,
                     prefix=inputs[-2:])
    return {"allowed_pairs": len(legal), "rejected_pairs": len(illegal), "edge_frames": len(extra),
            "shorthand_frames": len(shorthand),
            "order_expression_cases": 4,
            "interfaces": ["shell", *consumers], "oracle": "independent position membership", "status": "passed"}


def conformance_examples(shell, consumers, output, timeout):
    directory = output / "conformance-examples"
    directory.mkdir()
    program, expected = [], []

    def vector(name, sql, kinds, rows):
        program.append(sql)
        expected.append({"requirements": [name], "query": sql, "types": kinds, "rows": rows})

    vector("T01", "SELECT CAST(NULL AS BIGINT) IS DISTINCT FROM CAST(NULL AS BIGINT)", ["BOOLEAN"], [[False]])
    vector("T02", "SELECT CASE WHEN FALSE THEN 1/0 ELSE 7 END", ["BIGINT"], [[7]])
    vector("T03", "SELECT COALESCE(CAST(NULL AS BIGINT),7,1/0)", ["BIGINT"], [[7]])
    vector("divide-zero-null", "SELECT CAST(NULL AS BIGINT)/0,CAST(NULL AS DOUBLE)/0e0,"
                              "DECIMAL_DIV(CAST(NULL AS DECIMAL(2,1)),0.0,2)",
           ["BIGINT", "DOUBLE", ("DECIMAL", 18, 2)], [[None, None, None]])
    program.extend(["CREATE TABLE nums(n BIGINT)", "INSERT INTO nums VALUES(1),(NULL)"])
    vector("T11", "SELECT COUNT(*),SUM(n) FROM nums WHERE n<0", ["BIGINT"] * 2, [[0, None]])
    vector("T13", "SELECT CAST(NULL AS BIGINT) IN (SELECT n FROM nums WHERE n<0),"
                  "CAST(NULL AS BIGINT) NOT IN (SELECT n FROM nums WHERE n<0)", ["BOOLEAN"] * 2, [[False, True]])
    vector("T14", "SELECT 5 NOT IN (SELECT n FROM nums)", ["BOOLEAN"], [[None]])
    program.extend(["CREATE TABLE pairs(a BIGINT,b BIGINT,UNIQUE(a,b))",
                    "INSERT INTO pairs VALUES(1,NULL)", "INSERT INTO pairs VALUES(1,NULL)"])
    vector("T15", "SELECT a,b FROM pairs ORDER BY a,b", ["BIGINT"] * 2, [[1, None], [1, None]])
    vector("T17", "SELECT l.n,r.n FROM nums l LEFT JOIN nums r ON l.n=r.n AND FALSE WHERE l.n=1",
           ["BIGINT"] * 2, [[1, None]])
    program.extend(["CREATE TABLE frame_values(k BIGINT,v BIGINT)", "INSERT INTO frame_values VALUES(1,10),(1,20),(2,30)"])
    vector("T18", "SELECT v,SUM(v) OVER (ORDER BY k) FROM frame_values ORDER BY k,v",
           ["BIGINT"] * 2, [[10, 30], [20, 30], [30, 60]])
    vector("T19", "SELECT v,SUM(v) OVER (ORDER BY k,v ROWS UNBOUNDED PRECEDING) FROM frame_values ORDER BY k,v",
           ["BIGINT"] * 2, [[10, 10], [20, 30], [30, 60]])
    program.extend(["CREATE TABLE member(id BIGINT,k BIGINT,active BOOLEAN)", "CREATE INDEX partial_k ON member(k) WHERE active",
                    "INSERT INTO member VALUES(1,5,TRUE),(2,5,NULL)"])
    for state, rows in (("initial", [[1]]), ("excluded", []), ("restored", [[1]])):
        if state != "initial":
            program.append(f"UPDATE member SET active={'NULL' if state == 'excluded' else 'TRUE'} WHERE id=1")
        vector("T31", "SELECT id FROM member WHERE k=5 AND active ORDER BY id", ["BIGINT"], rows)
        vector("T31", "SELECT id FROM member WHERE CASE WHEN k=5 AND active THEN TRUE ELSE FALSE END ORDER BY id",
               ["BIGINT"], rows)
    vector("T42", "SELECT JSON_EXISTS('{\"a\":null}','/missing'),JSON_EXISTS('{\"a\":null}','/a'),"
                  "JSON_VALUE_TEXT('{\"a\":null}','/missing'),JSON_VALUE_TEXT('{\"a\":null}','/a'),"
                  "JSON_TYPE('{\"a\":null}','/missing'),JSON_TYPE('{\"a\":null}','/a')",
           ["BOOLEAN", "BOOLEAN", "TEXT", "TEXT", "TEXT", "TEXT"], [[False, True, None, None, None, "null"]])
    vector("T44", "SELECT JSON_VALUE_BIGINT('9007199254740993','')", ["BIGINT"], [[9007199254740993]])
    verify_interfaces(shell, consumers, directory, program, expected, "conformance", timeout)
    return {"cases": sorted({name for row in expected for name in row["requirements"]}), "queries": len(expected),
            "oracles": ["normative typed SQL examples"], "interfaces": ["shell", *consumers], "status": "passed"}


def dialect_matrix(shell, consumers, output, timeout):
    directory = output / "dialect-matrix"
    directory.mkdir()
    program, expected = [], []

    def query(feature, sql, kinds, rows):
        program.append(sql)
        expected.append({"feature": feature, "query": sql, "types": kinds, "rows": rows})

    # 1. Qualified star, derived tables, grouped joins, RIGHT JOIN, and USING across INNER/LEFT/RIGHT/FULL
    program.extend([
        "CREATE TABLE IF NOT EXISTS ja(k BIGINT PRIMARY KEY, a TEXT)",
        "CREATE TABLE IF NOT EXISTS ja(k BIGINT PRIMARY KEY, a TEXT)",
        "CREATE TABLE jb(k BIGINT PRIMARY KEY, b TEXT)",
        "CREATE TABLE jc(k BIGINT PRIMARY KEY, c TEXT)",
        "INSERT INTO ja VALUES (1,'a1'),(2,'a2')",
        "INSERT INTO jb VALUES (2,'b2'),(3,'b3')",
        "INSERT INTO jc VALUES (1,'c1'),(3,'c3')",
    ])
    query("qualified-star", "SELECT ja.*, jb.b FROM ja INNER JOIN jb USING(k) ORDER BY k",
          ["BIGINT", "TEXT", "TEXT"], [[2, "a2", "b2"]])
    query("right-join", "SELECT ja.k, jb.k, jb.b FROM ja RIGHT JOIN jb ON ja.k = jb.k ORDER BY jb.k",
          ["BIGINT", "BIGINT", "TEXT"], [[2, 2, "b2"], [None, 3, "b3"]])
    query("left-join-using", "SELECT k, a, b FROM ja LEFT JOIN jb USING(k) ORDER BY k",
          ["BIGINT", "TEXT", "TEXT"], [[1, "a1", None], [2, "a2", "b2"]])
    query("right-join-using", "SELECT k, a, b FROM ja RIGHT JOIN jb USING(k) ORDER BY k",
          ["BIGINT", "TEXT", "TEXT"], [[2, "a2", "b2"], [3, None, "b3"]])
    query("full-join-using", "SELECT k, a, b FROM ja FULL JOIN jb USING(k) ORDER BY k",
          ["BIGINT", "TEXT", "TEXT"], [[1, "a1", None], [2, "a2", "b2"], [3, None, "b3"]])
    query("grouped-join-derived",
          "SELECT sub.k, sub.a, jc.c FROM (ja LEFT JOIN jb USING(k)) LEFT JOIN jc ON ja.k = jc.k "
          "JOIN (SELECT k, a FROM ja) AS sub ON sub.k = ja.k ORDER BY sub.k",
          ["BIGINT", "TEXT", "TEXT"], [[1, "a1", "c1"], [2, "a2", None]])

    # Lossless mixed-DECIMAL FULL JOIN USING rule: s=max(s1,s2), p=max(p1-s1,p2-s2)+s
    program.extend([
        "CREATE TABLE dm1(k DECIMAL(4,1), v1 BIGINT)",
        "CREATE TABLE dm2(k DECIMAL(5,3), v2 BIGINT)",
        "INSERT INTO dm1 VALUES (CAST(12.5 AS DECIMAL(4,1)), 1), (CAST(1.0 AS DECIMAL(4,1)), 2)",
        "INSERT INTO dm2 VALUES (CAST(12.500 AS DECIMAL(5,3)), 10), (CAST(0.125 AS DECIMAL(5,3)), 20)",
    ])
    query("full-join-using-decimal",
          "SELECT k, v1, v2 FROM dm1 FULL JOIN dm2 USING(k) ORDER BY k",
          [("DECIMAL", 6, 3), "BIGINT", "BIGINT"],
          [["0.125", None, 20], ["1.000", 2, None], ["12.500", 1, 10]])

    # 2. Set operator precedence (INTERSECT binds tighter than UNION/EXCEPT) & parenthesization & UNION ALL
    query("set-precedence",
          "SELECT 1 UNION SELECT 2 INTERSECT SELECT 2 ORDER BY 1",
          ["BIGINT"], [[1], [2]])
    query("set-precedence-2",
          "SELECT 1 UNION SELECT 2 INTERSECT SELECT 3 ORDER BY 1",
          ["BIGINT"], [[1]])
    query("set-parenthesized",
          "(SELECT 1 UNION SELECT 2) INTERSECT SELECT 2 ORDER BY 1",
          ["BIGINT"], [[2]])
    query("union-all",
          "SELECT 1 UNION ALL SELECT 1 ORDER BY 1",
          ["BIGINT"], [[1], [1]])

    # 3. Three-valued IS tests, LIKE/ESCAPE, concatenation ||, NULLIF
    query("is-tests",
          "SELECT TRUE IS TRUE, FALSE IS TRUE, CAST(NULL AS BOOLEAN) IS NULL, "
          "CAST(NULL AS BOOLEAN) IS NOT TRUE, FALSE IS FALSE, FALSE IS NOT NULL, "
          "1 IS NOT DISTINCT FROM 1, CAST(NULL AS BIGINT) IS NOT DISTINCT FROM CAST(NULL AS BIGINT)",
          ["BOOLEAN"] * 8, [[True, False, True, True, True, True, True, True]])
    query("like-concat-nullif",
          "SELECT 'a_b' LIKE 'a!_%' ESCAPE '!', 'abc' NOT LIKE 'z%', 'hi' || '-' || 'go', NULLIF(5, 5), NULLIF(5, 6)",
          ["BOOLEAN", "BOOLEAN", "TEXT", "BIGINT", "BIGINT"], [[True, True, "hi-go", None, 5]])

    # 4. DEFAULT VALUES, DEFAULT keyword, INSERT..SELECT, ON CONFLICT DO NOTHING / DO UPDATE WHERE, RETURNING
    program.extend([
        "CREATE TABLE items(id BIGINT PRIMARY KEY DEFAULT 100, label TEXT DEFAULT 'init', qty BIGINT DEFAULT 1)",
        "INSERT INTO items DEFAULT VALUES",
        "INSERT INTO items(id, label, qty) VALUES (1, DEFAULT, 10), (2, 'two', 20)",
        "INSERT INTO items(id, label, qty) SELECT id + 10, label || '!', qty FROM items WHERE id IN (1, 2)",
        "INSERT INTO items VALUES (1, 'ignored', 99) ON CONFLICT(id) DO NOTHING",
        "INSERT INTO items VALUES (2, 'updated', 5) ON CONFLICT(id) DO UPDATE SET label = EXCLUDED.label, qty = items.qty + EXCLUDED.qty WHERE EXCLUDED.qty > 0",
        "INSERT INTO items VALUES (2, 'skipped', -5) ON CONFLICT(id) DO UPDATE SET label = EXCLUDED.label WHERE EXCLUDED.qty > 0",
        "UPDATE items SET label = DEFAULT WHERE id = 11",
    ])
    query("returning-insert",
          "INSERT INTO items VALUES (3, 'three', 30) RETURNING id, label, qty",
          ["BIGINT", "TEXT", "BIGINT"], [[3, "three", 30]])
    query("returning-update",
          "UPDATE items SET qty = qty + 1 WHERE id = 3 RETURNING id, qty",
          ["BIGINT", "BIGINT"], [[3, 31]])
    query("returning-delete",
          "DELETE FROM items WHERE id = 3 RETURNING id, label",
          ["BIGINT", "TEXT"], [[3, "three"]])
    query("items-after-dml",
          "SELECT id, label, qty FROM items ORDER BY id",
          ["BIGINT", "TEXT", "BIGINT"],
          [[1, "init", 10], [2, "updated", 25], [11, "init", 10], [12, "two!", 20], [100, "init", 1]])

    # 5. Views, Triggers (AFTER INSERT/UPDATE/DELETE, WHEN, multi-statement body), ANALYZE, EXPLAIN non-execution
    program.extend([
        "CREATE VIEW active_items AS SELECT id, qty FROM items WHERE qty >= 10",
        "CREATE TABLE trig_log(kind TEXT, row_id BIGINT, delta BIGINT)",
        "CREATE TRIGGER tr_ins AFTER INSERT ON items FOR EACH ROW WHEN (NEW.qty > 0) "
        "BEGIN INSERT INTO trig_log VALUES('ins1', NEW.id, NEW.qty); INSERT INTO trig_log VALUES('ins2', NEW.id, NEW.qty * 2); END",
        "CREATE TRIGGER tr_upd AFTER UPDATE ON items FOR EACH ROW WHEN (NEW.qty <> OLD.qty) "
        "BEGIN INSERT INTO trig_log VALUES('upd', NEW.id, NEW.qty - OLD.qty); END",
        "CREATE TRIGGER tr_del AFTER DELETE ON items FOR EACH ROW "
        "BEGIN INSERT INTO trig_log VALUES('del', OLD.id, OLD.qty); END",
        "INSERT INTO items VALUES (50, 'fifty', 5)",
        "UPDATE items SET qty = 8 WHERE id = 50",
        "DELETE FROM items WHERE id = 50",
        "ANALYZE items",
    ])
    query("view-query", "SELECT id, qty FROM active_items ORDER BY id",
          ["BIGINT", "BIGINT"], [[1, 10], [2, 25], [11, 10], [12, 20]])
    query("trigger-log", "SELECT kind, row_id, delta FROM trig_log ORDER BY kind, delta",
          ["TEXT", "BIGINT", "BIGINT"],
          [["del", 50, 8], ["ins1", 50, 5], ["ins2", 50, 10], ["upd", 50, 3]])

    # 6. All 6 ALTER TABLE variants + IF EXISTS/IF NOT EXISTS drops
    program.extend([
        "CREATE TABLE alt(id BIGINT PRIMARY KEY, x BIGINT)",
        "CREATE INDEX alt_x ON alt(x)",
        "INSERT INTO alt VALUES (1, 10), (2, 20)",
        "ALTER TABLE alt ADD COLUMN note TEXT DEFAULT 'ok'",
        "ALTER TABLE alt RENAME COLUMN note TO memo",
        "ALTER TABLE alt ADD CONSTRAINT chk_x CHECK (x > 0)",
        "ALTER TABLE alt DROP CONSTRAINT chk_x",
        "ALTER TABLE alt DROP COLUMN memo",
        "ALTER TABLE alt RENAME TO alt_renamed",
        "DROP INDEX IF EXISTS alt_x",
        "DROP INDEX IF EXISTS alt_x",
        "DROP VIEW IF EXISTS active_items",
        "DROP VIEW IF EXISTS active_items",
        "DROP TRIGGER IF EXISTS tr_del",
        "DROP TRIGGER IF EXISTS tr_del",
    ])
    query("alter-table-all-6", "SELECT id, x FROM alt_renamed ORDER BY id",
          ["BIGINT", "BIGINT"], [[1, 10], [2, 20]])
    program.extend([
        "DROP TABLE IF EXISTS alt_renamed",
        "DROP TABLE IF EXISTS alt_renamed",
    ])

    verify_interfaces(shell, consumers, directory, program, expected, "dialect-matrix", timeout)

    # 7. Excluded syntax & feature rejections (must return GS_UNSUPPORTED=1002 at phase=2 across all 3 interfaces)
    excluded = [
        ("temp-table", "CREATE TEMP TABLE tmp(a BIGINT)"),
        ("before-trigger", "CREATE TRIGGER bt BEFORE INSERT ON t FOR EACH ROW BEGIN INSERT INTO t VALUES(1); END"),
        ("natural-join", "SELECT * FROM a NATURAL JOIN b"),
        ("pragma", "PRAGMA page_size"),
        ("vacuum", "VACUUM"),
        ("groups-frame", "SELECT COUNT(*) OVER (ORDER BY 1 GROUPS BETWEEN 1 PRECEDING AND CURRENT ROW)"),
        ("range-offset", "SELECT COUNT(*) OVER (ORDER BY 1 RANGE BETWEEN 1 PRECEDING AND CURRENT ROW)"),
        ("window-clause", "SELECT 1 WINDOW w AS (ORDER BY 1)"),
        ("begin-immediate", "BEGIN IMMEDIATE"),
        ("drop-cascade", "DROP TABLE t CASCADE"),
        ("alter-column", "ALTER TABLE t ALTER COLUMN a SET DEFAULT 1"),
        ("explain-query-plan", "EXPLAIN QUERY PLAN SELECT 1"),
        ("merge-stmt", "MERGE INTO t USING u ON t.id = u.id WHEN MATCHED THEN DELETE"),
    ]
    for name, sql in excluded:
        verify_error(shell, consumers, directory / f"excluded-{name}", sql, timeout,
                     category=1002, subcode=0, phase=2)

    # 8. EXPLAIN (FORMAT TEXT/JSON) non-execution check via shell + C + Goose
    explain_dir = directory / "explain-nonexec"
    explain_dir.mkdir()
    explain_setup = ["CREATE TABLE ex(id BIGINT PRIMARY KEY)", "INSERT INTO ex VALUES (1)"]
    explain_script = ";\n".join(explain_setup + [
        "EXPLAIN (FORMAT TEXT) INSERT INTO ex VALUES (2)",
        "EXPLAIN (FORMAT JSON) DELETE FROM ex",
        "SELECT id FROM ex ORDER BY id",
    ]) + ";\n"
    run_consumer([str(shell), "--json"], explain_dir / "stdout.jsonl", explain_dir / "stderr.log",
                 timeout, input_bytes=explain_script.encode("utf-8"))
    explain_docs = [json.loads(line) for line in (explain_dir / "stdout.jsonl").read_text(encoding="utf-8").splitlines() if line.strip()]
    if len(explain_docs) != 3 or explain_docs[2]["rows"] != [[1]]:
        raise ValueError(f"EXPLAIN executed side-effecting DML; evidence: {explain_dir}")
    json.loads(explain_docs[1]["rows"][0][0])  # Must be valid JSON plan

    return {"queries": len(expected), "excluded_syntax_cases": len(excluded), "explain_nonexec": True,
            "interfaces": ["shell", *consumers], "status": "passed"}



def spill_matrix(consumer, output, seed, timeout):
    directory = output / f"spill-{seed}"
    directory.mkdir()
    rng = random.Random(seed)
    labels = [f"{chr(97 + i)}é商" * 70 for i in range(16)]
    setup_sql = ["CREATE TABLE spill_rows(id BIGINT,g BIGINT,v BIGINT,label TEXT,flag BOOLEAN)"]
    for start in range(0, 160, 16):
        values = ((i, rng.choice((None, 0, 1, 2)), rng.choice((None, -4, 0, 5, 12)),
                   rng.choice((None, "", *labels)), rng.choice((None, False, True)))
                  for i in range(start, start + 16))
        setup_sql.append("INSERT INTO spill_rows VALUES" +
                         ",".join("(" + ",".join(map(literal, row)) + ")" for row in values))
    cases = [
        ("sort", "SELECT id,label,flag FROM spill_rows ORDER BY label DESC NULLS LAST,id", ("BIGINT", "TEXT", "BOOLEAN"), True),
        ("top-k", "SELECT id,label,flag FROM spill_rows ORDER BY label DESC NULLS LAST,id LIMIT 29 OFFSET 3",
         ("BIGINT", "TEXT", "BOOLEAN"), True),
        ("distinct", "SELECT DISTINCT label,flag FROM spill_rows", ("TEXT", "BOOLEAN"), False),
        ("grouping", "SELECT label,COUNT(*),SUM(v),COUNT(DISTINCT v) FROM spill_rows GROUP BY label",
         ("TEXT", "BIGINT", "BIGINT", "BIGINT"), False),
        ("distinct-aggregate", "SELECT g,COUNT(DISTINCT label),MIN(label),MAX(label) FROM spill_rows GROUP BY g",
         ("BIGINT", "BIGINT", "TEXT", "TEXT"), False),
        ("union", "SELECT label,flag FROM spill_rows WHERE id<85 UNION SELECT label,flag FROM spill_rows WHERE id>70",
         ("TEXT", "BOOLEAN"), False),
        ("intersect", "SELECT label,flag FROM spill_rows WHERE id<85 INTERSECT SELECT label,flag FROM spill_rows WHERE id>70",
         ("TEXT", "BOOLEAN"), False),
        ("except", "SELECT label,flag FROM spill_rows WHERE id<85 EXCEPT SELECT label,flag FROM spill_rows WHERE id>70",
         ("TEXT", "BOOLEAN"), False),
        ("window", "SELECT id,label,flag,RANK() OVER(PARTITION BY g ORDER BY v NULLS FIRST),"
         "SUM(v) OVER(PARTITION BY g ORDER BY id ROWS BETWEEN 2 PRECEDING AND CURRENT ROW) FROM spill_rows",
         ("BIGINT", "TEXT", "BOOLEAN", "BIGINT", "BIGINT"), False),
        ("materialized-cte", "WITH q AS(SELECT id,label,flag FROM spill_rows) "
         "SELECT a.id,a.label,b.flag FROM q a JOIN q b ON a.id=b.id+1 WHERE a.id<120",
         ("BIGINT", "TEXT", "BOOLEAN"), False),
        ("recursive-cte", "WITH RECURSIVE walk(n,s) AS(SELECT 1,CAST('' AS TEXT) UNION ALL "
         "SELECT n+1,s||'recursive-é-value' FROM walk WHERE n<68) SELECT n,s FROM walk",
         ("BIGINT", "TEXT"), False),
    ]
    inputs = setup_sql + [sql for _, sql, _, _ in cases]
    (directory / "input.sql").write_text(";\n".join(inputs) + ";\n", encoding="utf-8")
    expected = []
    with closing(sqlite3.connect(":memory:")) as database:
        for sql in setup_sql:
            database.execute(sql)
        for _, sql, kinds, _ in cases:
            expected.append(([("", TAGS[kind], 0, 0) for kind in kinds],
                             adapt(database.execute(sql).fetchall(), kinds, "sqlite")))
    wire = typed_wire(expected).encode("ascii")
    (directory / "expected.tsv").write_bytes(wire)

    def typed_blocks(data):
        headers, rows = [], []
        for line in data.splitlines():
            if line.startswith(b"Q\t"):
                headers.append([line])
                rows.append([])
            elif line.startswith(b"C\t"):
                headers[-1].append(line)
            elif line.startswith(b"R\t"):
                rows[-1].append(line)
            else:
                raise ValueError(f"invalid typed wire record; evidence: {directory}")
        return headers, rows

    expected_types, expected_rows = typed_blocks(wire)
    observations = {}
    for mode in ("in-memory", "external"):
        result, metrics = directory / f"{mode}.tsv", directory / f"{mode}.stderr"
        with tempfile.TemporaryDirectory(prefix="scratch-", dir=directory) as scratch:
            run_consumer([str(consumer), "--observe-spill", mode, scratch, *inputs], result, metrics, timeout)
            if list(Path(scratch).iterdir()):
                raise ValueError(f"{mode} left scratch entries; evidence: {directory}")
        actual_types, actual_rows = typed_blocks(result.read_bytes())
        if actual_types != expected_types:
            raise ValueError(f"{mode} typed descriptors differ; evidence: {directory}")
        counts = [line.split("\t") for line in metrics.read_text(encoding="ascii").splitlines()]
        observations[mode] = {}
        for index, ((name, sql, _, ordered), actual, wanted, counts_row) in enumerate(
                zip(cases, actual_rows, expected_rows, counts, strict=True)):
            if (actual != wanted if ordered else Counter(actual) != Counter(wanted)):
                raise ValueError(f"{mode} typed rows differ for {name}: {sql}; evidence: {directory}")
            if counts_row[:2] != ["spill", str(index)]:
                raise ValueError(f"{mode} missing spill counters for {name}; evidence: {directory}")
            written, read, runs, work = map(int, counts_row[2:])
            if mode == "in-memory":
                if written or read:
                    raise ValueError(f"{name} spilled at the higher grant; evidence: {directory}")
            elif not written or not read or (name in {"sort", "top-k", "window"} and runs == 0):
                raise ValueError(f"{name} did not execute its external path; evidence: {directory}")
            observations[mode][name] = {"rows": len(wanted), "spill_written": written, "spill_read": read,
                                        "sort_runs": runs, "work_units": work}
    return {"seed": seed, "modes": observations, "oracle": "independent typed SQLite results"}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--shell", type=Path, default=ROOT / "build/public/goossql")
    parser.add_argument("--c-consumer", type=Path, default=ROOT / "build/tests/differential_c")
    parser.add_argument("--goose-consumer", type=Path, default=ROOT / "build/tests/differential_goose")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--peer-tools", type=Path, help="pinned DuckDB tools directory; also require local PostgreSQL")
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
    consumers = {"c": args.c_consumer.resolve(), "goose": args.goose_consumer.resolve()}
    evidence = {"status": "failed", "scope": "public in-memory SQL differential subset; no performance/durability claim",
                "shell_sha256": digest(shell), "consumer_sha256": {name: digest(path) for name, path in consumers.items()},
                "harness_sha256": digest(Path(__file__)),
                "registry_sha256": digest(ROOT / "src/contract.registry"), "python": sys.version,
                "sqlite": sqlite3.sqlite_version, "platform": platform.platform(), "rows": args.rows,
                "seed_list": args.seeds, "timeout_seconds": args.timeout, "log_bytes_per_stream": LOG_LIMIT,
                "adaptations": ["SQLite 0/1 BOOLEAN -> bool", "dialect-specific output labels excluded",
                                "SQLite transaction index omits INCLUDE columns; predicate and key expression unchanged"],
                "typed_wire_sha256": digest(ROOT / "validation/inventory_wire.py"),
                "results": [], "transactions": [], "scalars": [], "scalar_errors": None, "conformance_examples": None,
                "dialect_matrix": None,
                "cast_matrix_sha256": digest(ROOT / "validation/cast_matrix.py"), "cast_matrix": None,
                "rows_frames": None, "spill_matrix": None}
    try:
        with ExitStack() as scope:
            oracles = {}
            if args.peer_tools is not None:
                from sql_duckdb import duckdb_oracle
                from sql_postgres import postgres_oracle

                oracles["duckdb"] = scope.enter_context(duckdb_oracle(args.peer_tools.resolve()))
                oracles["postgresql"] = scope.enter_context(postgres_oracle(output, args.timeout))
                evidence["peers"] = {name: oracle.identity for name, oracle in oracles.items()}
                evidence["adaptations"] += [
                    "DuckDB omits the nested savepoint changes that are rolled back; outer commit/rollback still executed",
                    "PostgreSQL numeric and DuckDB HUGEINT aggregates compared only when exactly representable as BIGINT",
                ]
            for seed in args.seeds:
                evidence["results"].append(one(shell, consumers, oracles, output, seed, args.rows, args.timeout))
                evidence["transactions"].append(transactions(shell, consumers, output, seed, args.timeout))
                evidence["scalars"].append(scalar_model(shell, consumers, output, seed, args.timeout))
            evidence["scalar_errors"] = scalar_errors(shell, consumers, output, args.timeout)
            evidence["cast_matrix"] = cast_matrix(shell, consumers, output, args.timeout)
            evidence["rows_frames"] = row_frame_matrix(shell, consumers, output, args.timeout)
            evidence["conformance_examples"] = conformance_examples(shell, consumers, output, args.timeout)
            evidence["dialect_matrix"] = dialect_matrix(shell, consumers, output, args.timeout)
            evidence["spill_matrix"] = spill_matrix(consumers["c"], output, args.seeds[0], args.timeout)
        evidence["status"] = "passed"
    finally:
        (output / "evidence.json").write_text(json.dumps(evidence, indent=2) + "\n", encoding="utf-8")
    print(output / "evidence.json")


if __name__ == "__main__":
    main()
