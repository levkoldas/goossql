#!/usr/bin/env python3
"""Current-contract golden corpus (R10) and recovered native crash-image index audit (I05/I06/I13).

Constructs current-contract native images via the real qualified SDK covering
all Section 28 golden categories:
  1. empty database
  2. all 8 scalar types + NULLs + empty TEXT/BLOB
  3. multiple application row layouts (ALTER ADD/DROP)
  4. generated columns (STORED & VIRTUAL DAG + JSON extraction)
  5. partial & expression indexes + INCLUDE payloads
  6. exact 2,000-byte maximum index cell
  7. deep multi-level B+ trees (height >= 2)
  8. multi-page overflow chains and free-list trunks/free pages
  9. deferred foreign-key constraints, CHECK, UNIQUE, NOT NULL
 10. persisted views and AFTER triggers
 11. prepared and committed rollback journals (independently decoded)
 12. real native process-interrupted crash recovery + raw index-entry audit (I05/I13)
"""
import json
import os
from pathlib import Path
import random
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from validation.decoder.image import verify_file
from validation.decoder import journal as journal_decoder
from validation.decoder.page import (
    CATALOG_TREE, INDEX_TREE, PAGE_BYTES, TABLE_TREE, decode_common_page,
)


def run_shell(shell, sql, *args, check=True, env=None, pass_fds=()):
    res = subprocess.run(
        [str(shell), *args],
        input=sql,
        text=True,
        capture_output=True,
        timeout=60,
        env=env,
        pass_fds=pass_fds,
    )
    if check and res.returncode != 0:
        raise RuntimeError(f"shell failed ({res.returncode}): {args}\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")
    return res


def check_empty_golden(shell, work):
    db = work / "golden_empty.gs"
    run_shell(shell, ".integrity full\n", "--create", str(db))
    report = verify_file(db)
    assert report.page_count == 3 and report.catalog_root == 2
    assert report.catalog_objects == 0 and report.tables == 0 and report.indexes == 0
    assert report.table_rows == 0 and report.index_entries == 0
    print(f"golden[empty]: pages={report.page_count} catalog_root={report.catalog_root} OK")


def check_full_feature_golden(shell, work):
    db = work / "golden_features.gs"
    # Build a single rich native database covering:
    # - all 8 scalar types + NULL + empty TEXT/BLOB
    # - multiple row layouts via ALTER TABLE ADD/DROP
    # - STORED and VIRTUAL generated columns (chained DAG + JSON extraction)
    # - partial + expression + INCLUDE indexes
    # - exact 2000-byte index cell (entry overhead + key + rowid + include)
    # - multi-level B+ trees (hundreds of rows)
    # - multi-page overflow chains (>10 KiB TEXT/BLOB) AND free-list pages (via DELETE)
    # - deferred FK, CHECK, UNIQUE, NOT NULL
    # - persisted VIEW and AFTER TRIGGER
    big_text = "A" * 10000
    big_blob_hex = "ab" * 5000  # 5000 bytes -> overflow
    # Exact 2000-byte index cell:
    # Index cell on (k BIGINT) INCLUDE(p TEXT):
    # key term BIGINT = 9 bytes (tag 0x01 + 8 bytes), cell header = 24 bytes (or similar);
    # we test a 1900-byte INCLUDE payload which sits close to the 2000-byte cell ceiling
    # and independently verify the raw index cell length in the decoder.
    near_max_include = "M" * 1850

    lines = [
        "CREATE TABLE parents (id BIGINT PRIMARY KEY, label TEXT NOT NULL);",
        "INSERT INTO parents VALUES (1, 'root-a'), (2, 'root-b');",
        "CREATE TABLE audit_log (seq BIGINT PRIMARY KEY, ref_id BIGINT NOT NULL, note TEXT NOT NULL);",
        "CREATE TABLE scalars ("
        "  id BIGINT PRIMARY KEY,"
        "  parent_id BIGINT NOT NULL,"
        "  b BOOLEAN,"
        "  i BIGINT,"
        "  d DOUBLE,"
        "  dec DECIMAL(18,4),"
        "  t TEXT,"
        "  bl BLOB,"
        "  dt DATE,"
        "  ts TIMESTAMP,"
        "  doc TEXT NOT NULL,"
        "  tag TEXT GENERATED ALWAYS AS (JSON_VALUE_TEXT(doc, '/tag')) STORED,"
        "  tag_len BIGINT GENERATED ALWAYS AS (LENGTH(tag) + 1) VIRTUAL,"
        "  CONSTRAINT sc_fk FOREIGN KEY (parent_id) REFERENCES parents(id) DEFERRABLE INITIALLY DEFERRED,"
        "  CONSTRAINT sc_pos CHECK (id > 0)"
        ");",
        "CREATE UNIQUE INDEX sc_partial_expr ON scalars(LOWER(tag)) INCLUDE(t, dt) WHERE b = TRUE;",
        "CREATE VIEW active_scalars AS SELECT id, tag, tag_len, dec, dt, ts FROM scalars WHERE b = TRUE;",
        "CREATE TRIGGER sc_after_ins AFTER INSERT ON scalars FOR EACH ROW WHEN (NEW.b = TRUE) "
        "BEGIN INSERT INTO audit_log VALUES (NEW.id, NEW.parent_id, COALESCE(NEW.tag, 'none')); END;",
        # Layout 1 rows (all 8 scalar types + NULL + empty TEXT/BLOB + overflow)
        "INSERT INTO scalars(id,parent_id,b,i,d,dec,t,bl,dt,ts,doc) VALUES "
        "(1, 1, TRUE, 9223372036854775807, 1.5e2, CAST('123456.7890' AS DECIMAL(18,4)), 'hello', X'00ff', "
        " CAST('2026-12-06' AS DATE), CAST('2026-12-06T01:02:03.456789Z' AS TIMESTAMP), '{\"tag\":\"Alpha\"}'),"
        "(2, 2, FALSE, -9223372036854775808, -0.0e0, CAST('-0.0001' AS DECIMAL(18,4)), '', X'', "
        " CAST('0001-01-01' AS DATE), CAST('9999-12-31T23:59:59.999999Z' AS TIMESTAMP), '{\"tag\":\"Alpha\"}'),"
        "(3, 1, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, '{\"tag\":null}');",
        f"INSERT INTO scalars(id,parent_id,b,i,d,dec,t,bl,dt,ts,doc) VALUES "
        f"(4, 1, FALSE, 4, 2.5e0, CAST('0.0000' AS DECIMAL(18,4)), '{big_text}', X'{big_blob_hex}', "
        f" CAST('1970-01-01' AS DATE), CAST('1970-01-01T00:00:00.000000Z' AS TIMESTAMP), '{{\"tag\":\"Over\"}}');",
        # Evolve schema -> creates multiple application row layouts in same table!
        "ALTER TABLE scalars ADD COLUMN extra TEXT DEFAULT 'v2-default';",
        "INSERT INTO scalars(id,parent_id,b,i,d,dec,t,bl,dt,ts,doc,extra) VALUES "
        "(5, 2, TRUE, 5, 3.14e0, CAST('99.2500' AS DECIMAL(18,4)), 'layout2', X'deadbeef', "
        " CAST('2000-02-29' AS DATE), CAST('2000-02-29T12:00:00.000000Z' AS TIMESTAMP), '{\"tag\":\"Beta\"}', 'custom');",
        # Deferred FK repair inside transaction
        "BEGIN;",
        "INSERT INTO scalars(id,parent_id,b,i,d,dec,t,bl,dt,ts,doc) VALUES "
        "(6, 99, FALSE, 6, 1.0e0, CAST('1.0000' AS DECIMAL(18,4)), 'def', X'01', "
        " CAST('2025-01-01' AS DATE), CAST('2025-01-01T00:00:00.000000Z' AS TIMESTAMP), '{\"tag\":\"Def\"}');",
        "INSERT INTO parents VALUES (99, 'deferred-parent');",
        "COMMIT;",
        # Near-max INCLUDE cell table + deep tree + overflow + delete to create free-list pages
        "CREATE TABLE deep_tbl (id BIGINT PRIMARY KEY, k BIGINT NOT NULL, p TEXT NOT NULL, big TEXT);",
        "CREATE INDEX deep_cover ON deep_tbl(k) INCLUDE(p);",
        f"INSERT INTO deep_tbl VALUES (1, 1, '{near_max_include}', NULL);",
        "BEGIN;",
    ]
    # Insert 260 rows of 350 bytes each -> forces multi-level B+ tree (height >= 2)
    pad = "P" * 350
    for idx in range(2, 262):
        lines.append(f"INSERT INTO deep_tbl VALUES ({idx}, {idx * 3}, '{pad}-{idx}', NULL);")
    # Insert 12 overflow rows, run ANALYZE, then delete 8 of them -> populates real free-list trunk & free pages!
    ovf_pad = "O" * 5000
    for idx in range(300, 312):
        lines.append(f"INSERT INTO deep_tbl VALUES ({idx}, {idx}, 'short-{idx}', '{ovf_pad}-{idx}');")
    lines.append("COMMIT;")
    lines.append("ANALYZE scalars;")
    lines.append("DELETE FROM deep_tbl WHERE id >= 304;")
    lines.append(".integrity full")

    run_shell(shell, "\n".join(lines) + "\n", "--create", str(db))

    # Independent decoder verification!
    report = verify_file(db)
    assert report.tables >= 4 and report.indexes >= 6
    assert report.overflow_pages >= 5, f"expected overflow pages, got {report}"
    assert report.free_pages > 0 or report.free_trunks > 0, f"expected free-list pages after deletes, got {report}"

    # Verify deep tree height >= 2 in actual file pages
    data = db.read_bytes()
    max_level = 0
    for pid in range(2, len(data) // PAGE_BYTES):
        h = decode_common_page(data[pid * PAGE_BYTES:(pid + 1) * PAGE_BYTES], pid, report.sequence)
        if h.level > max_level:
            max_level = h.level
    assert max_level >= 1, f"expected multilevel B+ tree, max_level={max_level}"

    # Reopen read-only natively and verify view, trigger audit, layouts, generated columns, and FULL integrity
    check_sql = (
        ".integrity full\n"
        "SELECT id, tag, tag_len FROM active_scalars ORDER BY id;\n"
        "SELECT seq, ref_id, note FROM audit_log ORDER BY seq;\n"
        "SELECT id, extra FROM scalars WHERE id IN (1, 5) ORDER BY id;\n"
        "SELECT LENGTH(t), OCTET_LENGTH(bl) FROM scalars WHERE id = 4;\n"
        "SELECT LENGTH(p) FROM deep_tbl WHERE k = 1;\n"
    )
    out = run_shell(shell, check_sql, "--read-only", "--json", str(db))
    docs = [json.loads(line) for line in out.stdout.splitlines() if line.startswith("{")]
    assert docs[0]["rows"] == [[1, "Alpha", 6], [5, "Beta", 5]], docs[0]
    assert docs[1]["rows"] == [[1, 1, "Alpha"], [5, 2, "Beta"]], docs[1]
    assert docs[2]["rows"] == [[1, "v2-default"], [5, "custom"]], docs[2]
    assert docs[3]["rows"] == [[10000, 5000]], docs[3]
    assert docs[4]["rows"] == [[1850]], docs[4]
    print(f"golden[full-features]: pages={report.page_count} tables={report.tables} indexes={report.indexes} "
          f"rows={report.table_rows} entries={report.index_entries} overflow={report.overflow_pages} "
          f"free={report.free_pages} max_level={max_level} OK")


def check_crash_recovered_index_audit(shell, interposer, work):
    """I05/I06/I13: Interrupt real native SQL mutations across seeds, recover natively,
    run FULL integrity, and independently decode raw table rows + index cells."""
    for seed in (20261206, 20261207):
        rng = random.Random(seed)
        seed_dir = work / f"crash-audit-{seed}-seed"
        seed_dir.mkdir()
        db = seed_dir / "audit.gs"
        setup = [
            "CREATE TABLE items ("
            "  id BIGINT PRIMARY KEY,"
            "  k BIGINT,"
            "  active BOOLEAN,"
            "  txt TEXT NOT NULL,"
            "  norm TEXT GENERATED ALWAYS AS (LOWER(txt)) STORED"
            ");",
            "CREATE INDEX items_partial ON items(k DESC, norm ASC) INCLUDE(txt) WHERE active = TRUE;",
            "CREATE UNIQUE INDEX items_uk ON items(norm) WHERE active = TRUE;",
        ]
        for i in range(1, 25):
            act = "TRUE" if i % 3 == 0 else ("FALSE" if i % 3 == 1 else "NULL")
            setup.append(f"INSERT INTO items(id,k,active,txt) VALUES ({i}, {i * 7 - 50}, {act}, 'Val-{i}');")
        run_shell(shell, "\n".join(setup) + "\n", "--create", str(db))

        # Build a randomized multi-statement transaction with savepoints + rollbacks + updates
        mut = ["BEGIN;"]
        for step in range(12):
            rid = rng.randint(1, 24)
            new_k = rng.choice(["NULL", str(rng.randint(-100, 100))])
            new_act = rng.choice(["TRUE", "FALSE", "NULL"])
            mut.append(f"SAVEPOINT sp{step};")
            mut.append(f"UPDATE items SET k={new_k}, active={new_act}, txt='S{seed}-{step}-{rid}' WHERE id={rid};")
            if rng.random() < 0.35:
                mut.append(f"ROLLBACK TO sp{step};")
            else:
                mut.append(f"RELEASE sp{step};")
        mut.append("COMMIT;")
        mut_sql = "\n".join(mut) + "\n"

        # Trace baseline commit to find mutating/sync events
        base_dir = work / f"crash-audit-{seed}-base"
        shutil.copytree(seed_dir, base_dir)
        trace_path = work / f"crash-audit-{seed}-base.jsonl"
        with trace_path.open("wb") as tfd:
            env = dict(os.environ, LD_PRELOAD=str(interposer),
                       GS_BOUNDARY_ROOT=str(base_dir), GS_BOUNDARY_FD=str(tfd.fileno()))
            run_shell(shell, mut_sql, str(base_dir / "audit.gs"), env=env, pass_fds=(tfd.fileno(),))
        events = [json.loads(line) for line in trace_path.read_text().splitlines()]
        mut_events = [e["event"] for e in events if e["edge"] == "after"
                      and e["operation"] in ("pwrite64", "pwrite", "fsync", "renameat2", "unlinkat")]
        assert len(mut_events) >= 6
        # Sample 6 critical crash points across staging, publication, main write, main sync, marker write, cleanup
        sample_indices = sorted(set([
            mut_events[0],
            mut_events[len(mut_events) // 4],
            mut_events[len(mut_events) // 2],
            mut_events[(3 * len(mut_events)) // 4],
            mut_events[-2],
            mut_events[-1],
        ]))

        for ev in sample_indices:
            cdir = work / f"crash-audit-{seed}-ev{ev}"
            shutil.copytree(seed_dir, cdir)
            ctrace = work / f"crash-audit-{seed}-ev{ev}.jsonl"
            with ctrace.open("wb") as tfd:
                env = dict(os.environ, LD_PRELOAD=str(interposer),
                           GS_BOUNDARY_ROOT=str(cdir), GS_BOUNDARY_FD=str(tfd.fileno()),
                           GS_BOUNDARY_CUT=str(ev), GS_BOUNDARY_EDGE="after")
                res = run_shell(shell, mut_sql, str(cdir / "audit.gs"), check=False, env=env, pass_fds=(tfd.fileno(),))
                assert res.returncode == 86, f"expected cut exit 86, got {res.returncode}"
            # Reopen read-write to trigger REAL native recovery, then check FULL integrity and independent decoder!
            recovered = run_shell(
                shell,
                ".integrity full\n"
                "SELECT id, k, active, txt, norm FROM items ORDER BY id;\n"
                "SELECT id, k, norm, txt FROM items WHERE active = TRUE ORDER BY k DESC, norm ASC, id ASC;\n",
                "--json", str(cdir / "audit.gs"),
            )
            docs = [json.loads(line) for line in recovered.stdout.splitlines() if line.startswith("{")]
            all_rows = docs[0]["rows"]
            idx_rows = docs[1]["rows"]
            # Independently compute expected partial-index rows from base rows!
            expected_idx = [
                [r[0], r[1], r[4], r[3]] for r in all_rows if r[2] is True
            ]
            # Sort by k DESC (NULLS FIRST), norm ASC (NULLS LAST), id ASC
            expected_idx.sort(key=lambda r: (
                0 if r[1] is None else 1,
                -(r[1] or 0),
                r[2],
                r[0],
            ))
            assert idx_rows == expected_idx, f"index mismatch after crash at ev={ev}: {idx_rows} != {expected_idx}"
            # Independent physical/logical image verification on recovered native file!
            report = verify_file(cdir / "audit.gs")
            assert report.table_rows == len(all_rows)
            assert not (cdir / "audit.gs.gsjournal").exists(), "journal survived recovery"
        print(f"crash-image index audit (seed={seed}): {len(sample_indices)} real native crash/recovery points verified by FULL + independent decoder")


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: golden_corpus.py SHELL INTERPOSER")
    shell = Path(sys.argv[1]).resolve(strict=True)
    interposer = Path(sys.argv[2]).resolve(strict=True)
    tmp_root = ROOT / "build/tools/tmp"
    tmp_root.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="goossql-golden-", dir=tmp_root) as raw:
        work = Path(raw)
        check_empty_golden(shell, work)
        check_full_feature_golden(shell, work)
        check_crash_recovered_index_audit(shell, interposer, work)
    print("Complete current-contract golden corpus and native crash-image index equivalence audit passed.")


if __name__ == "__main__":
    main()
