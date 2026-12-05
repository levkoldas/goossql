#!/usr/bin/env python3
"""Open real production memory-pager bytes through the separate native read-only SDK."""
import argparse
from contextlib import closing
from dataclasses import asdict
import hashlib
import json
import math
from pathlib import Path
import random
import sqlite3
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from validation.decoder import catalog
from validation.decoder.image import verify_file
from validation.decoder.page import (
    BIGINT, BOOLEAN, CATALOG_TREE, INDEX_TREE, LEAF, NULL_PAGE, OVERFLOW, PAGE_BYTES, TABLE_TREE, TEXT,
    DecodeError, KeyTerm, TypeDescriptor, decode_common_page, decode_row_directory, encode_key, encode_row, seal_page,
)


def malformed_text(source, output, sequence, kind, needle):
    original = source.read_bytes()
    damaged = bytearray(original)
    locations = []
    for offset in range(0, len(damaged), PAGE_BYTES):
        page = original[offset:offset + PAGE_BYTES]
        header = decode_common_page(page, offset // PAGE_BYTES, sequence)
        if header.type_id == LEAF and header.flags == kind and needle in page:
            assert page.count(needle) == 1
            locations.append((offset, page.index(needle) + len(needle) - 2))
    assert len(locations) == 1, (kind, needle, locations)
    offset, position = locations[0]
    # Overlong U+002F changes no row length, slot, or escaped key terminator.
    damaged[offset + position:offset + position + 2] = b"\xc0\xaf"
    damaged[offset:offset + PAGE_BYTES] = seal_page(damaged[offset:offset + PAGE_BYTES])
    output.write_bytes(damaged)
    try:
        verify_file(output, max_bytes=64 * PAGE_BYTES)
    except DecodeError as error:
        assert error.status == 1013 and str(error) == "invalid UTF-8", error
    else:
        raise AssertionError("independent decoder accepted malformed stored TEXT")


def check_rejected_text(shell, output, *selects):
    for stage, (statement, phase) in enumerate([(".integrity full\n", 9), *((select, 4) for select in selects)]):
        result = subprocess.run([shell, "--read-only", "--json", output, "-"],
                                input=statement, capture_output=True, text=True, timeout=20)
        output.with_suffix(f".{stage}.stdout").write_text(result.stdout, encoding="utf-8")
        output.with_suffix(f".{stage}.stderr").write_text(result.stderr, encoding="utf-8")
        assert result.returncode == 4 and f"category=1013 subcode=1 phase={phase}" in result.stderr, result
        assert "cleanup=0" in result.stderr
    assert not output.with_name(output.name + ".gsjournal").exists()


def check_rejected_statistics(shell, original, output, sequence):
    assert original.count(b"GSSTAT02") == 1
    magic = original.index(b"GSSTAT02")
    offset = magic - magic % PAGE_BYTES
    header = decode_common_page(original[offset:offset + PAGE_BYTES], offset // PAGE_BYTES, sequence)
    assert header.type_id == OVERFLOW or (header.type_id == LEAF and header.flags == CATALOG_TREE)
    assert original[magic + 12:magic + 16] == bytes(4) and magic + 16 <= offset + PAGE_BYTES
    damaged = bytearray(original)
    damaged[magic + 12] = 1  # The reserved sampling metadata word must be zero.
    damaged[offset:offset + PAGE_BYTES] = seal_page(damaged[offset:offset + PAGE_BYTES])
    output.write_bytes(damaged)
    try:
        verify_file(output, max_bytes=64 * PAGE_BYTES)
    except DecodeError as error:
        assert error.status == 1013 and str(error) == "sampling metadata", error
    else:
        raise AssertionError("independent decoder accepted unsupported statistics metadata")
    result = subprocess.run([shell, "--read-only", "--json", output, "-"],
                            input="SELECT COUNT(*) FROM audit;\n", capture_output=True, text=True, timeout=20)
    output.with_suffix(".stderr").write_text(result.stderr, encoding="utf-8")
    assert result.returncode == 4 and not result.stdout and "category=1013 subcode=0 phase=1" in result.stderr, result
    assert output.read_bytes() == damaged and not output.with_name(output.name + ".gsjournal").exists()


def check_rejected_definitions(shell, image, original):
    changes = {
        catalog.VIEW: ("view-syntax", b"SELECT", b"$ELECT"),
        catalog.TRIGGER: ("trigger-unbound", b'INSERT INTO "audit"', b'INSERT INTO "bogus"'),
    }
    seen = set()

    def inspect(tree, owner, key, record, payload):
        if tree != CATALOG_TREE or record.kind not in changes:
            return
        assert record.kind not in seen
        seen.add(record.kind)
        label, before, after = changes[record.kind]
        start, width = record.fields[4]
        sql = bytes(payload[start:start + width])
        assert len(before) == len(after) and sql.count(before) == 1 and original.count(sql) == 1
        offset = original.index(sql) + sql.index(before)
        page_start = offset - offset % PAGE_BYTES
        assert offset + len(after) <= page_start + PAGE_BYTES
        damaged = bytearray(original)
        damaged[offset:offset + len(after)] = after
        damaged[page_start:page_start + PAGE_BYTES] = seal_page(damaged[page_start:page_start + PAGE_BYTES])
        target = image.with_name(f"{label}.gs")
        target.write_bytes(damaged)
        # The independent verifier checks wire structure, not SQL rebinding.
        verify_file(target, max_bytes=64 * PAGE_BYTES)
        result = subprocess.run([shell, "--read-only", "--json", target, "-"],
                                input="SELECT 1;\n", capture_output=True, text=True, timeout=20)
        target.with_suffix(".stderr").write_text(result.stderr, encoding="utf-8")
        assert result.returncode == 4 and not result.stdout and "category=1013 subcode=0 phase=1 effect=0" in result.stderr, result
        assert target.read_bytes() == damaged and not target.with_name(target.name + ".gsjournal").exists()

    verify_file(image, max_bytes=64 * PAGE_BYTES, observe=inspect)
    assert seen == changes.keys()


def check_rejected_overflow_padding(shell, original, output, headers):
    # The production fixture has two table BLOBs filled with this byte, each
    # ending in a short overflow fragment. Never modify their logical payload.
    fragment = next(header for header in headers if header.type_id == OVERFLOW and
                    header.item_count < PAGE_BYTES - 64 and
                    original[header.page_id * PAGE_BYTES + 64] == 170)
    offset = fragment.page_id * PAGE_BYTES
    damaged = bytearray(original)
    assert damaged[offset + PAGE_BYTES - 1] == 0
    damaged[offset + PAGE_BYTES - 1] = 1
    damaged[offset:offset + PAGE_BYTES] = seal_page(damaged[offset:offset + PAGE_BYTES])
    output.write_bytes(damaged)
    try:
        verify_file(output, max_bytes=64 * PAGE_BYTES)
    except DecodeError as error:
        assert error.status == 1013 and str(error) == "invalid overflow owner, length or padding", error
    else:
        raise AssertionError("independent decoder accepted nonzero overflow padding")
    sql = ("SELECT (SELECT OCTET_LENGTH(data) FROM document WHERE id=1) + "
           "(SELECT OCTET_LENGTH(ballast) FROM cover_churn WHERE id=1);\n")
    for name, command, phase in (("quick", ".integrity quick\n", 9), ("full", ".integrity full\n", 9),
                                 ("sql", sql, 4)):
        result = subprocess.run([shell, "--read-only", "--json", output, "-"],
                                input=command, capture_output=True, text=True, timeout=20)
        output.with_suffix(f".{name}.stdout").write_text(result.stdout, encoding="utf-8")
        output.with_suffix(f".{name}.stderr").write_text(result.stderr, encoding="utf-8")
        assert result.returncode == 4 and "category=1013 " in result.stderr, result
        assert f"phase={phase} " in result.stderr and "cleanup=0" in result.stderr, result
        if name == "sql":
            metadata, separator, rows = result.stdout.partition(',"rows":[')
            assert separator and not rows, result  # The shell streams metadata before the first step.
            assert json.loads(metadata + "}")["columns"][0]["type"] == "BIGINT", result
        else:
            assert f" page={fragment.page_id} " in result.stdout, result
    assert output.read_bytes() == damaged and not output.with_name(output.name + ".gsjournal").exists()


def index_program(seed):
    rng = random.Random(seed)
    program = ["CREATE TABLE witness(id BIGINT,k BIGINT,label TEXT,active BOOLEAN,"
               "derived BIGINT GENERATED ALWAYS AS (k+1) STORED,"
               "visible BIGINT GENERATED ALWAYS AS (derived+4) VIRTUAL,"
               "combined BIGINT GENERATED ALWAYS AS (derived+visible) STORED,"
               "CHECK(combined IS NULL OR combined=derived*2+4))",
               "CREATE INDEX ordered_payload ON witness(k DESC,id) INCLUDE(label,derived,visible,combined)",
               "CREATE INDEX partial_expression ON witness(visible+2 DESC) "
               "INCLUDE(label,derived,visible,combined) WHERE active AND visible>=4"]
    model = {}
    next_row, next_id = 1, 1

    def literal(value):
        if value is None:
            return "NULL"
        if isinstance(value, bool):
            return "TRUE" if value else "FALSE"
        if isinstance(value, str):
            return "'" + value.replace("'", "''") + "'"
        return str(value)

    def change():
        nonlocal next_row, next_id
        choice = rng.randrange(5) if model else 0
        k = rng.choice([None, -3, 0, 1, 2, 5])
        label = rng.choice([None, "", "é", "e\u0301", "l'amour", "🦆" * 120])
        active = rng.choice([None, False, True, True])
        if choice == 0:
            program.append("INSERT INTO witness(id,k,label,active) VALUES(" +
                           ",".join(map(literal, [next_id, k, label, active])) + ")")
            model[next_id] = next_row, k, label, active
            next_row += 1
            next_id += 1
            return
        ident = rng.choice(list(model))
        row_id, old_key, old_label, old_active = model[ident]
        if choice == 1:
            program.append(f"DELETE FROM witness WHERE id={ident}")
            del model[ident]
        else:
            column, value = [("label", label), ("active", active), ("k", k)][choice - 2]
            program.append(f"UPDATE witness SET {column}={literal(value)} WHERE id={ident}")
            model[ident] = (row_id, k if choice == 4 else old_key,
                            label if choice == 2 else old_label, active if choice == 3 else old_active)

    initial = "p" * 200
    for _ in range(72):
        # Keep an index large enough to have multiple actual leaf pages.
        program.append(f"INSERT INTO witness(id,k,label,active) VALUES({next_id},{next_id % 6},'{initial}',TRUE)")
        model[next_id] = next_row, next_id % 6, initial, True
        next_row += 1
        next_id += 1
    for turn in range(7):
        committed, before = model.copy(), next_row
        program.append("BEGIN")
        for _ in range(6):
            change()
        program.append("SAVEPOINT nested")
        branch, boundary = model.copy(), next_row
        for _ in range(5):
            change()
        program.append("SAVEPOINT nested")
        latest, latest_boundary = model.copy(), next_row
        for _ in range(3):
            change()
        program.extend(["ROLLBACK TO nested", "RELEASE nested"])
        model, next_row = latest, latest_boundary
        if turn % 2 == 1:
            program.append("ROLLBACK TO nested")
            model, next_row = branch, boundary
        program.append("RELEASE nested")
        if turn % 3 == 1:
            program.append("ROLLBACK")
            model, next_row = committed, before
        else:
            program.append("COMMIT")
    return program, model


def check_scan_boundary(shell, image, sequence):
    original = image.read_bytes()
    headers = [decode_common_page(original[at:at + PAGE_BYTES], at // PAGE_BYTES, sequence)
               for at in range(0, len(original), PAGE_BYTES)]
    first, = (page for page in headers if page.type_id == LEAF and page.flags == TABLE_TREE and
              page.auxiliary_zero == NULL_PAGE)
    second = headers[first.auxiliary_one]
    assert first.item_count >= 3 and second.auxiliary_zero == first.page_id
    damaged = bytearray(original)
    offset = second.page_id * PAGE_BYTES
    damaged[offset + 48:offset + 56] = NULL_PAGE.to_bytes(8, "little")
    damaged[offset:offset + PAGE_BYTES] = seal_page(damaged[offset:offset + PAGE_BYTES])
    target = image.with_name("nonreciprocal-table-leaf.gs")
    target.write_bytes(damaged)
    try:
        verify_file(target, max_bytes=64 * PAGE_BYTES)
    except DecodeError as error:
        assert error.status == 1013 and str(error) == "leaf sibling order", error
    else:
        raise AssertionError("independent decoder accepted a nonreciprocal leaf")
    prefix = None
    for name, path, limit in (("valid", image, first.item_count + 1),
                              ("prefix", target, first.item_count),
                              ("crossing", target, first.item_count + 1)):
        result = subprocess.run([shell, "--read-only", "--json", path, "-"],
                                input=f"SELECT -id FROM witness WHERE CASE WHEN id>0 THEN TRUE ELSE FALSE END LIMIT {limit};\n",
                                capture_output=True, text=True, timeout=20)
        target.with_suffix(f".{name}.stdout").write_text(result.stdout, encoding="utf-8")
        target.with_suffix(f".{name}.stderr").write_text(result.stderr, encoding="utf-8")
        if name == "crossing":
            assert result.returncode == 4 and "category=1013 subcode=0 phase=4" in result.stderr, result
        else:
            result.check_returncode()
            rows = json.loads(result.stdout)["rows"]
            assert len(rows) == limit
            if name == "valid":
                prefix = rows[:-1]
            else:
                assert rows == prefix
    assert target.read_bytes() == damaged and not target.with_name(target.name + ".gsjournal").exists()


def check_masked_row_order(shell, image, original, headers):
    typed = None
    payloads = {}

    def observe(tree, owner, key, record, payload):
        nonlocal typed
        if tree == CATALOG_TREE and record.kind == catalog.TABLE:
            start, width = record.fields[1]
            if payload[start:start + width] == b"typed":
                typed = owner
        elif tree == TABLE_TREE and owner == typed and key <= 2:
            payloads[key] = bytes(payload)

    verify_file(image, max_bytes=64 * PAGE_BYTES, observe=observe)
    before, after = (payloads[i] for i in (1, 2))
    assert original.count(before) == original.count(after) == 1
    first, second = original.index(before), original.index(after)
    page_id = first // PAGE_BYTES
    h = headers[page_id]
    assert h.flags == TABLE_TREE and h.type_id == LEAF and h.owner_id == typed and second // PAGE_BYTES == page_id
    row = decode_row_directory(after)
    assert row.field(1) == b"\0"
    flag = second + len(after) - len(row.values) + row.offsets[1]
    page = page_id * PAGE_BYTES
    damaged = bytearray(original)
    damaged[flag] = 2
    damaged[page:page + PAGE_BYTES] = seal_page(damaged[page:page + PAGE_BYTES])
    target = image.with_name("masked-corrupt-boolean.gs")
    target.write_bytes(damaged)
    try:
        verify_file(target, max_bytes=64 * PAGE_BYTES)
    except DecodeError as error:
        assert error.status == 1013 and str(error) == "boolean domain", error
    else:
        raise AssertionError("independent decoder accepted damaged BOOLEAN")

    sql = "SELECT id,flag FROM typed WHERE CASE WHEN id=0 THEN FALSE ELSE COALESCE(flag OR NOT flag,FALSE) END"
    for name, path, tail in (("valid", image, ""), ("prefix", target, " LIMIT 1"), ("damaged", target, "")):
        result = subprocess.run([shell, "--read-only", "--json", path, "-"], input=sql + tail + ";\n",
                                capture_output=True, text=True, timeout=20)
        target.with_suffix(f".{name}.stdout").write_text(result.stdout, encoding="utf-8")
        target.with_suffix(f".{name}.stderr").write_text(result.stderr, encoding="utf-8")
        first_row = ["-9223372036854775808", True]
        if name == "damaged":
            assert result.returncode == 4 and "category=1013 subcode=0 phase=4" in result.stderr, result
            assert "cleanup=0" in result.stderr
            assert json.loads(result.stdout + "]}")["rows"] == [first_row]
        else:
            result.check_returncode()
            assert json.loads(result.stdout)["rows"] == (
                [first_row, ["9223372036854775807", False]] if name == "valid" else [first_row])
    assert target.read_bytes() == damaged and not target.with_name(target.name + ".gsjournal").exists()


def check_index_membership(writer, shell, output):
    integer = TypeDescriptor(BIGINT)
    text = TypeDescriptor(TEXT, collation_id=1)
    boolean = TypeDescriptor(BOOLEAN)
    ordered = [KeyTerm(integer, True), KeyTerm(integer)]
    partial = [KeyTerm(integer, True)]
    results = []
    for seed in (20261114, 20261115, 20261116):
        target = output / f"index-audit-{seed}"
        target.mkdir()
        program, model = index_program(seed)
        (target / "mutation.sql").write_text(";\n".join(program) + ";\n", encoding="utf-8")
        image = target / "committed.gs"
        with image.open("xb") as data, (target / "writer.stderr").open("xb") as errors:
            subprocess.run([writer, *program], stdout=data, stderr=errors, check=True, timeout=30)
        with closing(sqlite3.connect(target / "expected-indexes.sqlite3")) as sorter:
            sorter.execute("CREATE TABLE expected(idx TEXT,key BLOB,rid INTEGER,value BLOB,PRIMARY KEY(idx,key,rid)) WITHOUT ROWID")
            expected_rows = {}
            expected_projection = []
            for ident, (row_id, key, label, active) in model.items():
                derived = None if key is None else key + 1
                visible = None if derived is None else derived + 4
                combined = None if derived is None else derived + visible
                included = encode_row([label, derived, visible, combined], [text, integer, integer, integer])
                expected_rows[row_id] = encode_row([ident, key, label, active, derived, combined],
                                                   [integer, integer, text, boolean, integer, integer])
                expected_projection.append([ident, key, label, active, derived, visible, combined])
                sorter.execute("INSERT INTO expected VALUES(?,?,?,?)",
                               ("ordered_payload", encode_key([key, ident], ordered), row_id, included))
                if active is True and visible is not None and visible >= 4:
                    expression = visible + 2
                    sorter.execute("INSERT INTO expected VALUES(?,?,?,?)",
                                   ("partial_expression", encode_key([expression], partial), row_id, included))
            sorter.commit()
            cursors, names = {}, set()
            seen_table_rows = 0

            def compare(kind, owner, key, decoded, payload):
                nonlocal seen_table_rows
                if kind == CATALOG_TREE and decoded.kind == catalog.INDEX:
                    start, width = decoded.fields[1]
                    name = bytes(payload[start:start + width]).decode("utf-8")
                    assert name in ("ordered_payload", "partial_expression") and name not in names
                    names.add(name)
                    cursors[owner] = iter(sorter.execute("SELECT key,rid,value FROM expected WHERE idx=? ORDER BY key,rid", (name,)))
                elif kind == TABLE_TREE:
                    assert key in expected_rows and payload == expected_rows.pop(key)
                    seen_table_rows += 1
                elif kind == INDEX_TREE:
                    assert (key[0], key[1], bytes(payload)) == next(cursors[owner], None), (seed, owner, key)

            report = verify_file(image, max_bytes=64 * PAGE_BYTES, observe=compare)
            assert names == {"ordered_payload", "partial_expression"}
            assert not expected_rows and seen_table_rows == report.table_rows == len(model)
            assert all(next(cursor, None) is None for cursor in cursors.values())
            assert report.index_entries == sorter.execute("SELECT COUNT(*) FROM expected").fetchone()[0]
            digest = hashlib.sha256(image.read_bytes()).hexdigest()
            expected_projection.sort(key=lambda row: row[0])
            projected = subprocess.run([shell, "--read-only", "--json", image, "-"],
                                       input=".integrity full\nSELECT id,k,label,active,derived,visible,combined FROM witness ORDER BY id;\n",
                                       capture_output=True, text=True, timeout=20)
            (target / "reader.stdout").write_text(projected.stdout, encoding="utf-8")
            (target / "reader.stderr").write_text(projected.stderr, encoding="utf-8")
            projected.check_returncode()
            integrity, observed = projected.stdout.splitlines()
            assert integrity.startswith("integrity category=0 code=0 ") and integrity.endswith(
                f" rows={report.table_rows} indexes={report.index_entries}"), integrity
            projection = json.loads(observed)
            assert [column["type"] for column in projection["columns"]] == [
                "BIGINT", "BIGINT", "TEXT", "BOOLEAN", "BIGINT", "BIGINT", "BIGINT"]
            for actual, expected in zip(projection["rows"], expected_projection, strict=True):
                assert all(type(a) is type(e) and a == e for a, e in zip(actual, expected, strict=True))
            assert hashlib.sha256(image.read_bytes()).hexdigest() == digest
            if seed == 20261114:
                check_scan_boundary(shell, image, report.sequence)
            results.append({"seed": seed, "statements": len(program), "report": asdict(report),
                            "engine_image_sha256": digest})
    (output / "index-membership.json").write_text(json.dumps(results, indent=2) + "\n", encoding="utf-8")
    print("three seeded savepoint histories: generated DAG, raw table/key/RowId/INCLUDE bytes, and native read-only typed rows matched")


def check_bulk_index(writer, shell, output):
    image = output / "bulk-index.gs"
    payload = "x" * 180
    with image.open("xb") as data:
        subprocess.run([
            writer, "CREATE TABLE bulk_rows(id BIGINT, payload TEXT)",
            "INSERT INTO bulk_rows WITH RECURSIVE q(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM q WHERE i<96) "
            f"SELECT i,'{payload}' FROM q",
            "CREATE INDEX bulk_cover ON bulk_rows(id DESC) INCLUDE(payload)",
        ], stdout=data, check=True, timeout=30)
    report = verify_file(image, max_bytes=64 * PAGE_BYTES)
    assert (report.indexes, report.table_rows, report.index_entries) == (1, 96, 96), report
    raw = image.read_bytes()
    headers = [decode_common_page(raw[page * PAGE_BYTES:(page + 1) * PAGE_BYTES], page, report.sequence)
               for page in range(report.page_count)]
    leaves = [page for page in headers if page.type_id == LEAF and page.flags == INDEX_TREE]
    assert len(leaves) > 2 and sum(page.item_count for page in leaves) == 96
    ordinary = [page.lower - 64 + PAGE_BYTES - page.upper for page in leaves if page.auxiliary_one != NULL_PAGE]
    assert all(3226 <= used <= 3629 for used in ordinary), ordinary
    query = "SELECT id,payload FROM bulk_rows WHERE id>=89 ORDER BY id DESC;\n"
    result = subprocess.run([shell, "--read-only", "--json", image, "-"],
                            input=".integrity full\nEXPLAIN (FORMAT JSON) " + query + query,
                            capture_output=True, text=True, check=True, timeout=20)
    image.with_suffix(".stdout").write_text(result.stdout, encoding="utf-8")
    integrity, explain, rows = result.stdout.splitlines()
    assert integrity.startswith("integrity category=0 code=0 ") and integrity.endswith(" rows=96 indexes=96"), integrity
    operators = json.loads(json.loads(explain)["rows"][0][0])["operators"]
    assert any(op.get("index_name") == "bulk_cover" and op["access_path"] == "covering_index_interval"
               for op in operators), operators
    assert json.loads(rows)["rows"] == [[i, payload] for i in range(96, 88, -1)]
    (output / "bulk-index.json").write_text(json.dumps({"leaves": len(leaves), "nonfinal_leaf_bytes": ordinary}) + "\n")


def check_streamed_rewrite(writer, shell, output):
    image = output / "streamed-rewrite.gs"
    long_text, inline_text = "a" * 5100, "b" * 610
    rows = 36
    expected = [[i, long_text if i % 4 == 0 else inline_text, i * 5] for i in range(1, rows + 1)]
    with image.open("xb") as data:
        subprocess.run([
            writer, "CREATE TABLE rewrite_rows(id BIGINT,payload TEXT)",
            f"INSERT INTO rewrite_rows WITH RECURSIVE q(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM q WHERE i<{rows}) "
            f"SELECT i,CASE WHEN i%4=0 THEN '{long_text}' ELSE '{inline_text}' END FROM q",
            "CREATE INDEX rewrites ON rewrite_rows(id DESC)",
            "ALTER TABLE rewrite_rows ADD COLUMN calc BIGINT GENERATED ALWAYS AS (id*5) STORED",
        ], stdout=data, check=True, timeout=30)
    schema = [TypeDescriptor(BIGINT), TypeDescriptor(TEXT, collation_id=1), TypeDescriptor(BIGINT)]
    pending = iter(expected)

    def compare(kind, owner, key, decoded, payload):
        if kind == TABLE_TREE:
            row = next(pending)
            assert key == row[0] and payload == encode_row(row, schema), (owner, key)

    report = verify_file(image, max_bytes=128 * PAGE_BYTES, observe=compare)
    assert next(pending, None) is None
    assert (report.table_rows, report.index_entries, report.overflow_pages) == (rows, rows, rows // 2), report
    assert report.free_pages >= rows // 2, report
    result = subprocess.run([shell, "--read-only", "--json", image, "-"],
                            input=".integrity full\nSELECT id,payload,calc FROM rewrite_rows ORDER BY id;\n",
                            capture_output=True, text=True, check=True, timeout=20)
    integrity, actual = result.stdout.splitlines()
    assert integrity.startswith("integrity category=0 code=0 ") and integrity.endswith(f" rows={rows} indexes={rows}")
    assert json.loads(actual)["rows"] == expected
    (output / "streamed-rewrite.json").write_text(json.dumps(asdict(report), indent=2) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("writer", type=Path)
    parser.add_argument("shell", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    args.output.mkdir()
    image = args.output / "document.gs"
    with image.open("xb") as data, (args.output / "writer.stderr").open("xb") as errors:
        subprocess.run([args.writer], stdout=data, stderr=errors, check=True, timeout=30)
    before = hashlib.sha256(image.read_bytes()).hexdigest()
    report = verify_file(image, max_bytes=64 * 4096)
    assert (report.catalog_objects, report.tables, report.indexes) == (14, 4, 5), report
    assert (report.table_rows, report.index_entries) == (20, 22) and report.overflow_pages >= 2, report
    (args.output / "image.json").write_text(json.dumps(asdict(report), indent=2, sort_keys=True) + "\n")
    covering = "SELECT id,inc FROM cover_churn WHERE k=1 AND id=1;"
    result = subprocess.run([args.shell, "--read-only", "--json", image, "-"],
                            input=".integrity full\n"
                                  "SELECT id,title,doubled,active,OCTET_LENGTH(data) AS size FROM document ORDER BY id;\n"
                                  "SELECT flag,ratio,amount,text_value,bytes_value,day_value,time_value,id,link FROM typed "
                                  "ORDER BY flag,ratio,amount,text_value,bytes_value,day_value,time_value,id;\n"
                                  f"EXPLAIN (FORMAT JSON) {covering}\n{covering}\n",
                            capture_output=True, text=True, timeout=20)
    (args.output / "reader.stdout").write_text(result.stdout, encoding="utf-8")
    (args.output / "reader.stderr").write_text(result.stderr, encoding="utf-8")
    result.check_returncode()
    integrity, document_json, typed_json, explain_json, covered_json = result.stdout.splitlines()
    assert integrity.startswith("integrity category=0 code=0 ") and integrity.endswith(" rows=20 indexes=22"), integrity
    query = json.loads(document_json)
    assert query["format"] == "goossql-json-1"
    assert [column["type"] for column in query["columns"]] == ["BIGINT", "TEXT", "BIGINT", "BOOLEAN", "BIGINT"]
    assert query["rows"] == [[1, "café", 2, True, 6200], [2, "retained", 4, True, None],
                             [3, "hidden", 6, False, 2], [4, "deferred parent", 8, True, None]]
    typed = json.loads(typed_json)
    assert typed["format"] == "goossql-json-1"
    assert [column["type"] for column in typed["columns"]] == [
        "BOOLEAN", "DOUBLE", "DECIMAL", "TEXT", "BLOB", "DATE", "TIMESTAMP", "BIGINT", "BIGINT"]
    assert (typed["columns"][2]["precision"], typed["columns"][2]["scale"]) == (18, 2)
    assert typed["rows"] == [
        [False, -1.25, "9999999999999999.99", "e\u0301", "0x", "9999-12-31",
         "9999-12-31T23:59:59.999999Z", "9223372036854775807", None],
        [True, 0.0, "-0.01", "é", "0x00ff", "0001-01-01",
         "1969-12-31T23:59:59.999999Z", "-9223372036854775808", 4],
        [None, None, None, None, None, None, None, 0, 1],
    ], typed["rows"]
    assert math.copysign(1.0, typed["rows"][1][1]) == 1.0
    operators = json.loads(json.loads(explain_json)["rows"][0][0])["operators"]
    scan, = (op for op in operators if op.get("index_name") == "cover_churn_idx")
    assert scan["access_path"] == "covering_index_interval"
    assert json.loads(covered_json)["rows"] == [[1, "updated after payload-only mutation"]]
    image_bytes = image.read_bytes()
    headers = [decode_common_page(image_bytes[page * PAGE_BYTES:(page + 1) * PAGE_BYTES], page, report.sequence)
               for page in range(report.page_count)]
    leaves = sum(page.type_id == LEAF and page.flags == INDEX_TREE and page.owner_id == scan["index_id"]
                 for page in headers)
    assert leaves > 1, "covering tree did not split after the payload update"
    check_rejected_statistics(args.shell, image_bytes, args.output / "statistics-reserved.gs", report.sequence)
    check_rejected_definitions(args.shell, image, image_bytes)
    check_rejected_overflow_padding(args.shell, image_bytes, args.output / "overflow-padding.gs", headers)
    check_masked_row_order(args.shell, image, image_bytes, headers)
    for label, kind, needle, sql in (
        ("table-text", TABLE_TREE, b"retained", "SELECT title FROM document WHERE id=2;\n"),
        ("included-text", INDEX_TREE, b"retained", "SELECT id+1,title FROM document WHERE active AND id+1=3;\n"),
        ("key-text", INDEX_TREE, "e\u0301".encode(), "SELECT flag,ratio,amount,text_value,bytes_value,day_value,time_value,id,link FROM typed "
                                                    "ORDER BY flag,ratio,amount,text_value,bytes_value,day_value,time_value,id;\n"),
    ):
        damaged = args.output / f"{label}.gs"
        malformed_text(image, damaged, report.sequence, kind, needle)
        digest = hashlib.sha256(damaged.read_bytes()).digest()
        if label == "table-text":
            predicate = " FROM document WHERE CASE WHEN id=2 THEN TRUE ELSE FALSE END;\n"
            valid = "SELECT id,doubled" + predicate
            result = subprocess.run([args.shell, "--read-only", "--json", damaged, "-"],
                                    input="EXPLAIN (FORMAT JSON) " + valid + valid,
                                    capture_output=True, text=True, check=True, timeout=20)
            explain, rows = map(json.loads, result.stdout.splitlines())
            assert any(op.get("access_path") == "table_scan" for op in json.loads(explain["rows"][0][0])["operators"]), explain
            assert rows["rows"] == [[2, 4]], rows
            check_rejected_text(args.shell, damaged, sql, "SELECT title_bytes" + predicate)
            scan = ("SELECT id,CASE WHEN title='café' THEN title ELSE 'other' END FROM document "
                    "WHERE title IS NOT NULL")
            crossing = subprocess.run([args.shell, "--read-only", "--json", damaged, "-"],
                                      input=scan + ";\n", capture_output=True, text=True, timeout=20)
            prefix = subprocess.run([args.shell, "--read-only", "--json", damaged, "-"],
                                    input=scan + " LIMIT 1;\n", capture_output=True, text=True, check=True, timeout=20)
            damaged.with_suffix(".byte-prefix.stdout").write_text(crossing.stdout, encoding="utf-8")
            damaged.with_suffix(".byte-prefix.stderr").write_text(crossing.stderr, encoding="utf-8")
            assert crossing.returncode == 4 and "category=1013 subcode=1 phase=4" in crossing.stderr, crossing
            assert "cleanup=0" in crossing.stderr
            assert json.loads(crossing.stdout + "]}")["rows"] == json.loads(prefix.stdout)["rows"] == [[1, "café"]], crossing
        else:
            check_rejected_text(args.shell, damaged, sql)
        assert hashlib.sha256(damaged.read_bytes()).digest() == digest
    assert hashlib.sha256(image.read_bytes()).hexdigest() == before
    assert not (args.output / (image.name + ".gsjournal")).exists()
    (args.output / "database.sha256").write_text(f"{before}  {image.name}\n", encoding="ascii")
    check_index_membership(args.writer, args.shell, args.output)
    check_bulk_index(args.writer, args.shell, args.output)
    check_streamed_rewrite(args.writer, args.shell, args.output)
    print(f"canonical image: covering indexes, streamed table rewrite, malformed statistics, overflow padding and stored TEXT checked: {args.output}")


if __name__ == "__main__":
    main()
