#!/usr/bin/env python3
"""Black-box public-C-API shell contract fixtures; run after building the shell."""
import csv
import hashlib
import json
import pathlib
import subprocess
import sys
import tempfile

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parents[2] / "validation"))
from cast_matrix import cast_cases

SHELL = pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else "build/public/goossql").resolve()


def dot(value):
    return '"' + str(value).replace('"', '""') + '"'


def run(script, *arguments, expected=0):
    if isinstance(script, str):
        script = script.encode("utf-8")
    process = subprocess.run([str(SHELL), *map(str, arguments)], input=script,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    assert process.returncode == expected, (process.returncode, expected, process.stdout, process.stderr)
    return process


def documents(process):
    return [json.loads(line) for line in process.stdout.decode("utf-8").splitlines()]


def select(database, sql):
    return documents(run(sql, "--json", database))[0]["rows"]


def build_metadata():
    output = run(".diagnostics build\n").stdout.decode("utf-8").strip()
    fields_text, compiler = output.split(" compiler=", 1)
    fields = dict(field.split("=", 1) for field in fields_text.split())
    registry = (pathlib.Path(__file__).resolve().parents[2] / "src/contract.registry").read_bytes()
    revisions = dict(line.split("=", 1) for line in registry.decode("ascii").splitlines())
    for name in ("format", "sql", "catalog", "key", "checksum", "schema_expression", "statistics"):
        assert fields[name] == revisions[f"revision.{name}"]
    assert fields["registry_sha256"] == hashlib.sha256(registry).hexdigest()
    assert int(fields["registry_bytes"]) == len(registry)
    manifest = json.loads(SHELL.with_name("build-metadata.json").read_text())
    sdk = manifest["sdk_version"]["record"]
    canonical = json.dumps(sdk["inputs"], ensure_ascii=True, sort_keys=True, separators=(",", ":")).encode("ascii")
    assert fields["build_sha256"] == sdk["build_sha256"] == hashlib.sha256(canonical).hexdigest()
    assert compiler == sdk["inputs"]["goose"]["version"]
    for key, filename in (("c", "goossql_generated.c"), ("header", "goossql_generated.h")):
        with SHELL.with_name(filename).open("rb") as stream:
            assert sdk["inputs"]["generated"][key] == hashlib.file_digest(stream, "sha256").hexdigest()
    for name in ("engine", "shared_library"):
        artifact = manifest[name]
        path = SHELL.with_name(pathlib.Path(artifact["path"]).name)
        with path.open("rb") as stream:
            assert hashlib.file_digest(stream, "sha256").hexdigest() == artifact["sha256"]


def splitter():
    script = """-- ; CREATE TRIGGER BEGIN END
CREATE TABLE source(id BIGINT PRIMARY KEY, payload TEXT);
CREATE TABLE audit(id BIGINT);
CREATE /* ; */ TRIGGER record_insert AFTER INSERT ON source FOR EACH ROW
WHEN (CASE WHEN NEW.id > 0 THEN TRUE ELSE FALSE END)
BEGIN
 INSERT INTO audit VALUES (CASE WHEN NEW.id > 0 THEN NEW.id ELSE 0 END);
 -- internal ; END
 INSERT INTO audit VALUES (NEW.id);
END;
INSERT INTO source VALUES (1,'it''s; /* not a comment */ -- still text');
SELECT payload AS "name;with""quote" FROM source;
SELECT COUNT(*) AS n FROM audit; /* trailing ; */
SELECT X'3b' AS raw
"""
    output = documents(run(script, "--json"))
    assert output[0]["rows"] == [["it's; /* not a comment */ -- still text"]]
    assert output[0]["columns"][0]["name"] == 'name;with"quote'
    assert output[1]["rows"] == [[2]]
    assert output[2]["rows"] == [["0x3b"]]
    assert run("-- only a comment\n/* ; */").stdout == b""
    for bad in ("SELECT 'unterminated", "/* unterminated", "SELECT (1;", "CREATE TRIGGER t AFTER INSERT ON x FOR EACH ROW BEGIN INSERT INTO x VALUES(1);"):
        run(bad, expected=3)
    run(b"--\xff\n", expected=3)
    run(b".help\0\n", expected=2)
    run(".unknown\nSELECT 99;", expected=2)
    stopped = run('SELECT 1 AS "first"; SELECT FROM; SELECT 99 AS never;', "--json", expected=3)
    assert documents(stopped)[0]["rows"] == [[1]]
    assert len(documents(stopped)) == 1
    assert b"SELECT FROM" not in stopped.stderr
    run("SELECT '" + "a" * 1048576, expected=6)


def scalar_rows(expressions):
    select_list = ", ".join(f"{sql} AS c{i}" for i, (sql, _, _) in enumerate(expressions))
    result, = documents(run(f"SELECT {select_list};", "--json"))
    expected = [value for _, _, value in expressions]
    assert result["rows"] == [expected], (select_list, result["rows"], expected)
    for i, (_, declared, value) in enumerate(expressions):
        column = result["columns"][i]
        if declared.startswith("DECIMAL("):
            precision, scale = map(int, declared[8:-1].split(","))
            assert column == {"name": f"c{i}", "type": "DECIMAL", "precision": precision,
                              "scale": scale, "encoding": "decimal-string"}
        else:
            assert column["name"] == f"c{i}" and column["type"] == declared
        if type(value) is bool:
            assert result["rows"][0][i] is value


def scalar_failure(sql, category, operation):
    result = run(f"SELECT {sql};", "--json", expected=3)
    assert f"{operation}: category={category} ".encode() in result.stderr, (sql, result.stderr)
    # The JSON shell streams its schema before stepping but cannot emit or
    # close a result row when evaluation of that first row fails.
    if operation == "step":
        assert result.stdout.endswith(b'],"rows":['), (sql, result.stdout)
    else:
        assert result.stdout == b"", (sql, result.stdout)


def builtins():
    scalar_rows([
        ("ABS(-9)", "BIGINT", 9), ("ABS(-1.25e0)", "DOUBLE", 1.25),
        ("ABS(CAST('-1.25' AS DECIMAL(5,2)))", "DECIMAL(5,2)", "1.25"),
        ("SIGN(-9)", "BIGINT", -1), ("SIGN(-1.0)", "BIGINT", -1), ("SIGN(1e0)", "BIGINT", 1),
        ("ROUND(1.355,2)", "DECIMAL(18,2)", "1.36"), ("DECIMAL_DIV(1.0,8.0,2)", "DECIMAL(18,2)", "0.12"),
        ("LENGTH('é🪿')", "BIGINT", 2), ("OCTET_LENGTH('é🪿')", "BIGINT", 6),
        ("LENGTH(X'0001')", "BIGINT", 2), ("OCTET_LENGTH(X'0001')", "BIGINT", 2),
        ("SUBSTRING('aéz',2,1)", "TEXT", "é"), ("SUBSTRING('aéz',2)", "TEXT", "éz"),
        ("SUBSTRING(X'00ff01',2,1)", "BLOB", "0xff"), ("SUBSTRING(X'00ff01',2)", "BLOB", "0xff01"),
        ("POSITION('é','aé')", "BIGINT", 2), ("POSITION(X'ff',X'00ff')", "BIGINT", 2),
        ("POSITION('z','é')", "BIGINT", 0), ("POSITION(X'',X'')", "BIGINT", 1),
        ("LOWER('AÉZ')", "TEXT", "aÉz"), ("UPPER('aéz')", "TEXT", "AéZ"),
        ("TRIM('  \t é \t  ')", "TEXT", "\t é \t"), ("REPLACE('aaa','aa','x')", "TEXT", "xa"),
        ("CONCAT('a','é')", "TEXT", "aé"), ("CONCAT('a',NULL)", "TEXT", None),
        ("HEX(X'00ff')", "TEXT", "00ff"), ("UNHEX('00Ff')", "BLOB", "0x00ff"),
        ("COALESCE(CAST(NULL AS BIGINT),42,1/0)", "BIGINT", 42), ("NULLIF('a','a')", "TEXT", None),
        ("CASE 2 WHEN 2 THEN 7 ELSE 1/0 END", "BIGINT", 7),
        ("'é' LIKE '_'", "BOOLEAN", True), ("'é%' LIKE '_!%' ESCAPE '!'", "BOOLEAN", True),
        ("'É' NOT LIKE 'é'", "BOOLEAN", True),
    ])
    stamp = "TIMESTAMP '2000-01-01T00:01:02.000003+01:00'"
    scalar_rows([
        ("DATE_ADD_DAYS(DATE '2000-02-28',1)", "DATE", "2000-02-29"),
        ("DATE_DIFF_DAYS(DATE '2000-02-28',DATE '2000-03-01')", "BIGINT", -2),
        ("TIMESTAMP_ADD_MICROS(TIMESTAMP '1970-01-01T00:00:00Z',-1)", "TIMESTAMP",
         "1969-12-31T23:59:59.999999Z"),
        (f"TIMESTAMP_DIFF_MICROS(TIMESTAMP '1999-12-31T23:01:02.000004Z',{stamp})", "BIGINT", 1),
        *((f"EXTRACT({part} FROM DATE '2000-02-29')", "BIGINT", value)
          for part, value in zip(("YEAR", "MONTH", "DAY"), (2000, 2, 29), strict=True)),
        *((f"EXTRACT({part} FROM {stamp})", "BIGINT", value)
          for part, value in zip(("YEAR", "MONTH", "DAY", "HOUR", "MINUTE", "SECOND", "MICROSECOND"),
                                 (1999, 12, 31, 23, 1, 2, 3), strict=True)),
        ("CURRENT_TIMESTAMP = CURRENT_TIMESTAMP()", "BOOLEAN", True),
    ])
    encoded = """'{"a/b":[null, { "v":"é" }],"t":true,"d":1.245}'"""
    scalar_rows([
        (f"JSON_VALID({encoded})", "BOOLEAN", True),
        (r"""JSON_VALID('{"a":1,"\u0061":2}')""", "BOOLEAN", False),
        (f"JSON_EXISTS({encoded},'/a~1b/0')", "BOOLEAN", True),
        (f"JSON_EXISTS({encoded},'/a~1b/2')", "BOOLEAN", False),
        (f"JSON_TYPE({encoded},'/a~1b/0')", "TEXT", "null"),
        (f"JSON_QUERY({encoded},'/a~1b/1')", "TEXT", '{ "v":"é" }'),
        (f"JSON_VALUE_TEXT({encoded},'/a~1b/1/v')", "TEXT", "é"),
        (f"JSON_VALUE_TEXT({encoded},'/a~1b/0')", "TEXT", None),
        ("JSON_VALUE_BIGINT('-9223372036854775808','')", "BIGINT", "-9223372036854775808"),
        (f"JSON_VALUE_DECIMAL({encoded},'/d',4,2)", "DECIMAL(4,2)", "1.24"),
        ("JSON_VALUE_DOUBLE('1.25e0','')", "DOUBLE", 1.25),
        (f"JSON_VALUE_BOOLEAN({encoded},'/t')", "BOOLEAN", True),
        (f"JSON_VALUE_BOOLEAN({encoded},'/missing')", "BOOLEAN", None),
    ])
    for sql in ("ABS()", "SUBSTRING('x')", "ROUND(1.0,1+1)", "EXTRACT(HOUR FROM DATE '2000-01-01')",
                "POSITION(X'00','x')", "JSON_VALUE_DECIMAL('1','',19,2)"):
        scalar_failure(sql, 1004, "prepare")
    for sql in ("ABS(-9223372036854775808)", "SUBSTRING('x',0)", "DECIMAL_DIV(1.0,0.0,2)",
                "REPLACE('x','','z')", "UNHEX('f')", "'a' LIKE 'a!' ESCAPE '!'",
                "DATE_ADD_DAYS(DATE '9999-12-31',1)", "JSON_VALUE_BIGINT('1.5','')"):
        scalar_failure(sql, 1005, "step")
    for sql in ("JSON_TYPE('bad','')", "JSON_QUERY('{}','/~2')", """JSON_VALUE_BIGINT('"7"','')"""):
        scalar_failure(sql, 1004, "step")
    decimal_division = run("SELECT 1.0 / 2.0;", "--json", expected=3)
    assert b"prepare: category=1002 subcode=1 phase=2 " in decimal_division.stderr
    assert decimal_division.stderr.endswith(b" hint=Use DECIMAL_DIV(a,b,literal_scale) for DECIMAL division\n")
    assert not decimal_division.stdout and b"1.0 / 2.0" not in decimal_division.stderr


def casts():
    permitted, nulls, rejected_pairs, rejected_values = cast_cases()
    for group in (*permitted, *nulls):
        scalar_rows(group)
    for _, sql, category, _ in (*rejected_pairs, *rejected_values):
        scalar_failure(sql, category, "step")


def index_union_plan():
    setup = """CREATE TABLE t(a BIGINT,b BIGINT,v BIGINT);
CREATE INDEX by_a ON t(a);
CREATE INDEX by_b ON t(b) WHERE b IS NOT NULL;
INSERT INTO t VALUES(1,7,42),(1,8,42),(2,7,42),(NULL,7,43),(NULL,NULL,0);
"""
    query = "SELECT v FROM t WHERE a=1 OR b=7 ORDER BY v"
    plan, result, fallback = documents(run(setup + f"EXPLAIN (FORMAT JSON) {query};\n{query};\n"
                                           "EXPLAIN (FORMAT JSON) SELECT v FROM t WHERE a=1 OR b IS NULL;",
                                           "--json"))
    graph = json.loads(plan["rows"][0][0])
    operators = {op["id"]: op for op in graph["operators"]}
    union, = [op for op in operators.values() if op["access_path"] == "row_id_union"]
    distinct = operators[union["left"]]
    lookup = operators[union["right"]]
    assert distinct["operator"] == "DISTINCT" and distinct["memory"]["spill_capable"]
    assert lookup["access_path"] == "row_id_lookup" and lookup["index_id"] == 0
    identity, = distinct["required_fields"]
    assert lookup["row_identity_field_id"] == identity and identity not in union["projected_fields"]
    branch_scans = [op for op in operators.values() if op["access_path"] == "index_row_ids"]
    assert {op["index_name"] for op in branch_scans} == {"by_a", "by_b"}
    assert all(op["required_fields"] == [identity] and op["row_identity_field_id"] == identity and
               op["index_bounds"] for op in branch_scans)
    assert result["rows"] == [[42], [42], [42], [43]]
    assert "row_id_union" not in {op["access_path"] for op in json.loads(fallback["rows"][0][0])["operators"]}


def hash_join_plan():
    setup = """
CREATE TABLE a(id BIGINT PRIMARY KEY,k BIGINT);
CREATE TABLE b(id BIGINT PRIMARY KEY,k BIGINT);
INSERT INTO a WITH RECURSIVE q(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM q WHERE i<48) SELECT i,i%7 FROM q;
INSERT INTO b WITH RECURSIVE q(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM q WHERE i<48) SELECT i,i%7 FROM q;
"""
    clauses = [
        "a JOIN b ON b.k=a.k",
        "a JOIN b ON b.id=a.id",
        "a JOIN b ON CASE WHEN b.k=a.k THEN TRUE ELSE FALSE END",
        "a JOIN b ON JSON_EXISTS('bad','') AND b.k=a.k",
    ]
    plans = documents(run(setup + "".join(f"EXPLAIN (FORMAT JSON) SELECT COUNT(*) FROM {clause};\n"
                                          for clause in clauses), "--json"))
    paths = []
    for plan in plans:
        graph = json.loads(plan["rows"][0][0])
        join, = (node for node in graph["operators"] if node["operator"] == "JOIN")
        paths.append(join["access_path"])
    assert paths == ["hash_join", "indexed_nested_loop", "nested_loop", "nested_loop"], paths


def reordered_join_plan():
    setup = """
CREATE TABLE many(id BIGINT,k BIGINT);
CREATE TABLE anchor(id BIGINT);
INSERT INTO many WITH RECURSIVE q(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM q WHERE i<48) SELECT i,7 FROM q;
INSERT INTO anchor VALUES(3),(NULL);
ANALYZE many;
ANALYZE anchor;
"""
    three = "SELECT a.id,b.id,c.id FROM many a JOIN many b ON a.k=b.k JOIN anchor c ON b.id=c.id ORDER BY a.id"
    outer = three.replace("many a JOIN", "many a LEFT JOIN", 1)
    chain = "many a0" + "".join(f" JOIN many a{i} ON a{i-1}.id=a{i}.id" for i in range(1, 10))
    wide = f"SELECT a0.id,c.id FROM {chain} JOIN anchor c ON a9.id=c.id ORDER BY a0.id"
    plans = documents(run(setup + "".join(f"EXPLAIN (FORMAT JSON) {query};\n{query};\n"
                                          for query in (three, outer, wide)), "--json"))
    for i, expected in enumerate(("connected_subset_dp", None, "join_beam")):
        graph = json.loads(plans[2 * i]["rows"][0][0])
        operators = {op["id"]: op for op in graph["operators"]}
        choices = [op for op in operators.values() if op["operator"] == "JOIN_CHOICE"]
        if expected is None:
            assert not choices
        else:
            choice, = choices
            assert choice["access_path"] == expected
            assert choice["projected_fields"] == operators[choice["left"]]["projected_fields"]
            assert choice["projected_fields"] == operators[choice["right"]]["projected_fields"]
    rows = [[i, 3, 3] for i in range(1, 49)]
    assert plans[1]["rows"] == rows and plans[3]["rows"] == rows
    assert plans[5]["rows"] == [[3, 3]]
    unordered = three.removesuffix(" ORDER BY a.id")
    empty, prefix_row, ordered = documents(run(setup + f"{unordered} LIMIT 0;\n"
                                               f"{unordered} LIMIT 1 OFFSET 47;\n"
                                               f"{three} LIMIT 1 OFFSET 3;", "--json"))
    assert empty["rows"] == [] and len(prefix_row["rows"]) == 1 and prefix_row["rows"][0] in rows
    assert ordered["rows"] == [[4, 3, 3]]
    many = "many t0" + "".join(f" CROSS JOIN many t{i}" for i in range(1, 64))
    prefix = "CREATE TABLE many(id BIGINT); INSERT INTO many VALUES(1);\n"
    assert documents(run(prefix + f"SELECT t0.id FROM {many};", "--json"))[0]["rows"] == [[1]]
    refused = run(prefix + f"SELECT t0.id FROM {many} CROSS JOIN many overflow;", expected=6)
    assert b"prepare: category=1011 " in refused.stderr


def skew_join_estimates():
    setup = """
CREATE TABLE key_left(id BIGINT,k DECIMAL(7,2));
CREATE TABLE key_right(id BIGINT,k DECIMAL(9,3));
CREATE TABLE anchor(id BIGINT);
INSERT INTO key_left WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<40)
    SELECT i,CAST(CASE WHEN i<=32 THEN 1.25 WHEN i<=36 THEN 2.50 ELSE NULL END AS DECIMAL(7,2)) FROM n;
INSERT INTO key_right WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<40)
    SELECT i,CAST(CASE WHEN i<=32 THEN 1.250 WHEN i<=36 THEN 2.500 ELSE NULL END AS DECIMAL(9,3)) FROM n;
INSERT INTO anchor WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<40) SELECT i FROM n;
ANALYZE key_left; ANALYZE key_right; ANALYZE anchor;
"""
    query = "SELECT COUNT(*) FROM key_left a JOIN key_right b ON a.k=b.k JOIN anchor c ON a.id=c.id"
    observation = f"EXPLAIN (FORMAT JSON) {query};\n{query};\n"
    change = "UPDATE key_right SET k=CAST(CASE WHEN k=1.250 THEN 2.500 ELSE 1.250 END AS DECIMAL(9,3)) WHERE k IS NOT NULL;\n"
    script = setup + observation + "BEGIN; SAVEPOINT s;\n" + change + observation
    script += "ROLLBACK TO s;\n" + observation + "RELEASE s;\n" + change + "COMMIT;\n" + observation
    script += "ANALYZE key_right;\n" + observation
    plans = documents(run(script, "--json"))
    generations = []
    for i, (actual, stale) in enumerate(((1040, False), (256, True), (1040, False), (256, True), (256, False))):
        graph = json.loads(plans[2 * i]["rows"][0][0])
        estimates = [op["estimated_rows"] for op in graph["operators"] if op["operator"] == "JOIN"]
        assert any(abs(estimate - actual) <= 1 for estimate in estimates) != stale, estimates
        assert plans[2 * i + 1]["rows"] == [[actual]]
        assert ("statistics_stale" in graph["warnings"]) == stale, graph["warnings"]
        generations.append(graph["statistics_generation"])
    fresh = generations[0]
    assert generations == [fresh, fresh + 1, fresh, fresh + 1, fresh + 2], generations


def index_cardinality():
    setup = """
CREATE TABLE unique_keys(id BIGINT, k BIGINT UNIQUE);
CREATE TABLE skew(id BIGINT, k BIGINT);
CREATE INDEX skew_k ON skew(k);
INSERT INTO skew WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<96)
    SELECT i,i FROM n;
INSERT INTO unique_keys SELECT id,CASE WHEN id<=12 THEN NULL ELSE k END FROM skew;
ANALYZE unique_keys; ANALYZE skew;
"""
    nullable = "SELECT id FROM unique_keys WHERE k IS NULL ORDER BY id"
    strict = "SELECT id FROM unique_keys WHERE k=34"
    nonunique = "SELECT id FROM skew WHERE k=1 ORDER BY id"

    def observe(query):
        return f"EXPLAIN (FORMAT JSON) {query};\n{query};\n"

    observations = (observe(nullable) + observe(strict) + observe(nonunique) +
                    "BEGIN; SAVEPOINT s; UPDATE skew SET k=1;\n" + observe(nonunique) +
                    "ROLLBACK TO s;\n" + observe(nonunique) + "RELEASE s; UPDATE skew SET k=1; COMMIT;\n" +
                    "ANALYZE skew;\n" + observe(nonunique))
    plans = documents(run(setup + observations, "--json"))

    def scan(i):
        graph = json.loads(plans[2 * i]["rows"][0][0])
        entry, = (op for op in graph["operators"] if op["operator"] == "SCAN")
        return entry

    assert scan(0)["access_path"] == "index_interval" and scan(0)["estimated_rows"] == 12
    assert scan(1)["access_path"] == "index_interval" and scan(1)["estimated_rows"] == 1
    assert scan(2)["index_name"] == "skew_k" and scan(2)["estimated_rows"] == 1
    assert scan(3)["index_name"] == "skew_k" and scan(3)["estimated_rows"] > 1
    assert scan(4)["index_name"] == "skew_k" and scan(4)["estimated_rows"] == 1
    assert scan(5)["access_path"] == "table_scan"
    assert [plan["rows"] for plan in plans[1::2]] == [
        [[i] for i in range(1, 13)], [[34]], [[1]], [[i] for i in range(1, 97)], [[1]], [[i] for i in range(1, 97)],
    ]


def ordered_join_plan():
    setup = """
CREATE TABLE a(id BIGINT,k BIGINT,probe BIGINT);
CREATE INDEX ordering ON a(k,id) INCLUDE(probe);
CREATE TABLE b(id BIGINT PRIMARY KEY,target BIGINT);
CREATE TABLE c(id BIGINT PRIMARY KEY);
INSERT INTO a WITH RECURSIVE q(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM q WHERE i<64)
    SELECT i,CASE WHEN i>56 THEN NULL ELSE i%8 END,1+i%8 FROM q;
INSERT INTO b VALUES(1,8),(2,7),(3,6),(4,5),(5,4),(6,3),(7,2),(8,1);
INSERT INTO c SELECT id FROM b;
ANALYZE a; ANALYZE b; ANALYZE c;
"""
    chain = " FROM b JOIN c ON b.target=c.id JOIN a ON a.probe=b.id ORDER BY "
    statements = [select + chain + order + " LIMIT 3 OFFSET 3"
                  for select, order in (
                      ("SELECT a.id AS item,b.id,c.id", "a.k DESC,item DESC"),
                      ("SELECT a.id AS item,b.id,c.id", "a.k DESC NULLS LAST,item DESC"),
                      ("SELECT a.id AS item,b.id,c.id", "a.k DESC,item DESC,b.id"),
                      ("SELECT a.id AS item,100/(a.id-1)", "a.k DESC,item DESC"),
                  )]
    results = documents(run(setup + "".join(f"EXPLAIN (FORMAT JSON) {sql};\n" for sql in statements) +
                            "".join(f"{sql};\n" for sql in statements[:3]), "--json"))
    for i, result in enumerate(results[:4]):
        operators = json.loads(result["rows"][0][0])["operators"]
        sort, = (op for op in operators if op["operator"] == "SORT")
        assert sort["access_path"] == ("index_order" if i == 0 else "operator"), operators
        if i == 0:
            assert any(op.get("index_name") == "ordering" and op["index_reverse"] for op in operators)
    assert results[4]["rows"] == results[6]["rows"] == [[61,6,3],[60,5,4],[59,4,5]]
    assert results[5]["rows"] == [[31,8,1],[23,8,1],[15,8,1]]


def interchange(root):
    exported = root / "typed.csv"
    encoded = root / "typed.json"
    # Specification §10 requires an explicit CAST when decimal precision differs:
    # -0.01 is DECIMAL(2,2), not the column's DECIMAL(18,2).
    script = """CREATE TABLE typed(id BIGINT PRIMARY KEY, amount DECIMAL(18,2), payload TEXT, raw BLOB,
flag BOOLEAN, born DATE, stamp TIMESTAMP, ratio DOUBLE);
INSERT INTO typed VALUES(9223372036854775807,1234567890123456.78,'a,"b"\nline',X'00ff3b',TRUE,DATE '0001-01-01',TIMESTAMP '1969-12-31T23:59:59.999999Z',1.25e0);
INSERT INTO typed VALUES(-9223372036854775808,CAST(-0.01 AS DECIMAL(18,2)),'\\N',X'',FALSE,DATE '9999-12-31',TIMESTAMP '9999-12-31T23:59:59.999999Z',-0.0e0);
INSERT INTO typed VALUES(3,NULL,'',NULL,NULL,NULL,NULL,NULL);
"""
    script += f".export csv {dot(exported)} {dot('SELECT * FROM typed ORDER BY id')} --newline=crlf\n"
    script += f".export json {dot(encoded)} {dot('SELECT * FROM typed ORDER BY id')}\n"
    script += "CREATE TABLE copy(id BIGINT PRIMARY KEY, amount DECIMAL(18,2), payload TEXT, raw BLOB, flag BOOLEAN, born DATE, stamp TIMESTAMP, ratio DOUBLE);\n"
    script += f".import {dot(exported)} copy --newline=crlf --transaction=atomic --batch-rows=1\n"
    script += "SELECT * FROM copy ORDER BY id;\n"
    output = documents(run(script, "--json"))[0]
    saved = json.loads(encoded.read_text(encoding="utf-8"))
    assert saved == output
    assert output["format"] == "goossql-json-1"
    assert output["rows"][0][0] == "-9223372036854775808"
    assert output["rows"][0][1] == "-0.01"
    assert output["rows"][0][2] == "\\N"
    assert output["rows"][0][3] == "0x"
    assert output["rows"][0][5:] == ["9999-12-31", "9999-12-31T23:59:59.999999Z", -0.0]
    assert output["rows"][1] == [3, None, "", None, None, None, None, None]
    assert output["rows"][2][0] == "9223372036854775807"
    assert output["rows"][2][1] == "1234567890123456.78"
    assert output["rows"][2][2] == 'a,"b"\nline'
    assert output["rows"][2][3] == "0x00ff3b"
    assert output["rows"][2][5:7] == ["0001-01-01", "1969-12-31T23:59:59.999999Z"]
    assert output["columns"][0]["encoding"] == "number-or-decimal-string"
    assert output["columns"][1] == {"name": "amount", "type": "DECIMAL", "precision": 18, "scale": 2, "encoding": "decimal-string"}
    with exported.open(newline="", encoding="utf-8") as stream:
        parsed = list(csv.reader(stream))
    assert parsed[0] == ["id", "amount", "payload", "raw", "flag", "born", "stamp", "ratio"]
    assert b'"\\N"' in exported.read_bytes()
    run(f".export csv {dot(exported)} {dot('SELECT 1')}\n", expected=4)
    assert json.loads(encoded.read_text(encoding="utf-8")) == saved
    run(f".export csv {dot(root / 'not-a-query.csv')} {dot('CREATE TABLE nope(id BIGINT)')}\n", expected=2)

    custom = root / "custom.csv"
    custom.write_bytes(b"payload;id\r\n'has;separator';1\r\n'a''b';2\r\nNULL;3\r\n'NULL';4")
    command = f".import {dot(custom)} t --delimiter=';' --quote=\"'\" --null=NULL --newline=crlf\n"
    output = documents(run("CREATE TABLE t(id BIGINT, payload TEXT);\n" + command + "SELECT * FROM t ORDER BY id;", "--json"))[0]
    assert output["rows"] == [[1, "has;separator"], [2, "a'b"], [3, None], [4, "NULL"]]
    raw = root / "raw.csv"
    raw.write_bytes(b"raw\n\xff\x00\n")
    output = documents(run(f"CREATE TABLE t(raw BLOB);\n.import {dot(raw)} t --utf8=blob\nSELECT raw FROM t;", "--json"))[0]
    assert output["rows"] == [["0xff00"]]
    strict = run(f"CREATE TABLE t(raw BLOB);\n.import {dot(raw)} t --utf8=strict\n", expected=5)
    assert b"row=2 column=1" in strict.stderr
    textnul = root / "textnul.csv"
    textnul.write_bytes(b"value\n\x00\n")
    assert documents(run(f"CREATE TABLE t(value TEXT);\n.import {dot(textnul)} t\nSELECT value FROM t;", "--json"))[0]["rows"] == [["\0"]]


def csv_failures(root):
    cases = [
        (b'id,payload\n1,"bad"after\n', "", 2, 2),
        (b'id,payload\n1,bad"quote\n', "", 2, 2),
        (b'id,payload\n1,"unterminated', "", 2, 2),
        (b'id,payload\n1,\xff\n', "", 2, 2),
        (b'id,payload\n1,xx\n', "--max-field=1", 1, 1),
        (b'id,payload\n1,xx\r\n', "--newline=lf", 2, 2),
        (b'id,payload\n1,xx\n', "--newline=crlf", 1, 2),
        (b'id,payload\nx,xx\n', "", 2, 1),
        (b'id,payload\n1\n', "", 2, 2),
        (b'id,id\n1,2\n', "", 1, 2),
        (b'unknown\n1\n', "", 1, 1),
    ]
    for index, (data, options, row, column) in enumerate(cases):
        path = root / f"invalid-{index}.csv"
        path.write_bytes(data)
        failed = run(f"CREATE TABLE t(id BIGINT, payload TEXT);\n.import {dot(path)} t {options}\n", expected=5)
        assert f"row={row} column={column}".encode() in failed.stderr, failed.stderr
    small = root / "small.csv"
    small.write_text("1,abc\n", encoding="utf-8")
    failed = run(f"CREATE TABLE t(id BIGINT, payload TEXT);\n.import {dot(small)} t --header=off --batch-bytes=2\n", expected=5)
    assert b"row=1 column=1" in failed.stderr
    run(f"CREATE TABLE t(id BIGINT, payload TEXT); BEGIN;\n.import {dot(small)} t --header=off\n", expected=2)
    run(".csv --delimiter=, --quote=,\n", expected=2)
    run(".csv --batch-rows=18446744073709551616\n", expected=2)


def transactions(root):
    path = root / "partial.csv"
    path.write_text("id,payload\n1,a\n2,b\n3,\"bad\"tail\n", encoding="utf-8")
    for mode, expected_rows in (("atomic", []), ("per-batch", [[1, "a"]])):
        database = root / f"{mode}.db"
        run("CREATE TABLE t(id BIGINT PRIMARY KEY,payload TEXT);", "--create", database)
        failure = run(f".import {dot(path)} t --transaction={mode} --batch-rows=1\nSELECT 99;", database, expected=5)
        assert b"row=4 column=2" in failure.stderr
        assert select(database, "SELECT * FROM t ORDER BY id;") == expected_rows
    duplicate = root / "duplicate.csv"
    duplicate.write_text("id,payload\n1,a\n2,b\n1,c\n", encoding="utf-8")
    for mode, expected_rows in (("atomic", []), ("per-batch", [[1, "a"], [2, "b"]])):
        database = root / f"constraint-{mode}.db"
        run("CREATE TABLE t(id BIGINT PRIMARY KEY,payload TEXT);", "--create", database)
        failure = run(f".import {dot(duplicate)} t --transaction={mode} --batch-rows=1\n", database, expected=3)
        assert b"row=4 column=0" in failure.stderr
        assert select(database, "SELECT * FROM t ORDER BY id;") == expected_rows


def administration(root):
    database = root / "source.db"
    backup = root / "backup.db"
    manifest = root / "backup.manifest"
    restored = root / "restored.db"
    compacted = root / "compacted.db"
    script = "CREATE TABLE t(id BIGINT PRIMARY KEY); INSERT INTO t VALUES (42);\n"
    script += ".trace on\n.stats on\nSELECT id FROM t;\n.trace off\n.stats off\n.diagnostics statement\n"
    for what in ("memory", "limits", "state", "capabilities", "build"):
        script += f".diagnostics {what}\n"
    script += f".integrity quick\n.integrity full\n.backup {dot(backup)} {dot(manifest)}\n"
    script += f".compact {dot(compacted)}\n.restore {dot(backup)} {dot(restored)} {dot(manifest)}\n"
    output = run(script, "--create", database)
    assert b"trace event=" in output.stderr
    assert b"SELECT id" not in output.stderr
    assert b"state=0" in output.stdout
    counters = next(line for line in output.stdout.decode().splitlines() if line.startswith("statement version="))
    fields = dict(item.split("=", 1) for item in counters.split()[1:])
    assert int(fields["rows_emitted"]) == 1
    assert int(fields["work_units"]) > 0
    assert all(name in fields for name in ("rows_scanned", "index_probes", "key_comparisons", "decoded_bytes",
                                          "cache_hits", "cache_misses", "peak_live_bytes", "peak_retained_bytes",
                                          "spill_bytes_written", "spill_bytes_read", "hash_partitions", "sort_runs"))
    for phase in ("prepare", "execution", "sync", "cleanup"):
        assert f"timing phase={phase} ns=".encode() in output.stdout
    assert b"registry_sha256=" in output.stdout
    assert manifest.read_bytes()[:8] == b"GSMAN001"
    assert len(manifest.read_bytes()) == 132
    assert select(restored, "SELECT id FROM t;") == [[42]]
    assert select(compacted, "SELECT id FROM t;") == [[42]]
    corrupt_manifest = root / "bad.manifest"
    data = bytearray(manifest.read_bytes())
    data[96] ^= 1  # First SHA-256 byte; all descriptor fields remain valid.
    corrupt_manifest.write_bytes(data)
    rejected = root / "rejected.db"
    run(f".restore {dot(backup)} {dot(rejected)} {dot(corrupt_manifest)}\n", expected=4)
    assert not rejected.exists()
    run(f".restore {dot(backup)} {dot(database)}\n", database, expected=3)
    assert select(database, "SELECT id FROM t;") == [[42]]


def migration(root):
    source = root / "migration-source.gs"
    target = root / "migration-target.gs"
    plan = root / "migration.sql"
    program = ("CREATE TABLE result(k BIGINT PRIMARY KEY, payload BLOB);\n"
               "CREATE INDEX result_payload ON result(payload);\n"
               ".copy 2\nSELECT id+10, payload FROM seed ORDER BY id;\n"
               "INSERT INTO result VALUES (?,?);\n"
               ".check\nSELECT COUNT(*)=3 FROM result;\n")
    plan.write_text(program, encoding="utf-8")
    caps = run(".diagnostics capabilities\n").stdout
    if b"qualified_durable=0" in caps:
        refused = run("", "--migrate", source, target, plan, expected=3)
        assert b"category=1002" in refused.stderr and refused.stdout == b""
        assert list(root.iterdir()) == [plan]
        target.write_bytes(b"existing destination")
        refused = run("", "--migrate", source, target, plan, expected=3)
        assert b"category=1002" in refused.stderr and target.read_bytes() == b"existing destination"
        assert set(root.iterdir()) == {plan, target}
        print("offline migration refused without touching either database or creating staging state: unqualified backend")
        return
    run("CREATE TABLE seed(id BIGINT PRIMARY KEY,payload BLOB);"
        "INSERT INTO seed VALUES(1,X'00ff'),(2,NULL),(3,X'');", "--create", source)
    run("CREATE TABLE old(value BIGINT); INSERT INTO old VALUES(42);", "--create", target)
    original, old = source.read_bytes(), target.read_bytes()
    run("", "--migrate", source, source, plan, expected=2)
    plan.write_text(program + ".check\nSELECT FALSE;\n", encoding="utf-8")
    failure = run("", "--migrate", source, target, plan, expected=5)
    assert b"exactly one non-NULL TRUE" in failure.stderr and target.read_bytes() == old
    failed_staging = set(root.glob(".goossql-*"))
    assert len(failed_staging) == 1
    plan.write_text(program, encoding="utf-8")
    success = run("", "--migrate", source, target, plan)
    assert b"migration pages=" in success.stdout and source.read_bytes() == original
    assert set(root.glob(".goossql-*")) == failed_staging
    rows, = documents(run("SELECT k,payload FROM result ORDER BY k;", "--json", "--read-only", target))
    assert rows["rows"] == [[11, "0x00ff"], [12, None], [13, "0x"]]
    print("offline migration preserved the locked source and published only the validated replacement")


def main():
    mode = sys.argv[2:]
    if mode not in ([], ["--build-only"], ["--memory-only"], ["--migration-only"]):
        raise SystemExit("usage: behavior.py [shell [--build-only | --memory-only | --migration-only]]")
    if mode == ["--migration-only"]:
        with tempfile.TemporaryDirectory(prefix="goossql-migration-") as directory:
            migration(pathlib.Path(directory))
        return
    build_metadata()
    if mode == ["--build-only"]:
        print("shell version details match the canonical registry and SDK build manifest")
        return
    splitter()
    builtins()
    casts()
    index_union_plan()
    hash_join_plan()
    reordered_join_plan()
    skew_join_estimates()
    index_cardinality()
    ordered_join_plan()
    with tempfile.TemporaryDirectory(prefix="goossql-shell-") as directory:
        root = pathlib.Path(directory)
        interchange(root)
        csv_failures(root)
        if mode == ["--memory-only"]:
            print("shell memory fixtures passed: built-ins, casts, plans and typed CSV/JSON")
            return
        transactions(root)
        administration(root)
    print("shell behavior fixtures passed")


if __name__ == "__main__":
    main()
