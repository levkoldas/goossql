#!/usr/bin/env python3
"""Black-box public-C-API shell contract fixtures; run after building the shell."""
import csv
import json
import pathlib
import subprocess
import sys
import tempfile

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


def main():
    splitter()
    with tempfile.TemporaryDirectory(prefix="goossql-shell-") as directory:
        root = pathlib.Path(directory)
        interchange(root)
        csv_failures(root)
        transactions(root)
        administration(root)
    print("shell behavior fixtures passed")


if __name__ == "__main__":
    main()
