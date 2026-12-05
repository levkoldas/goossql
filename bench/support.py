"""Bounded typed loading, SQL splitting, and independent result identities."""
from contextlib import closing
import csv
from datetime import date
from decimal import Decimal
import hashlib
import json
from pathlib import Path
import re
import sqlite3
import struct

import dataset

ROOT = Path(__file__).resolve().parents[1]
PREFIX = b"goossql-native-result-v1\0"
BATCH_ROWS = 512


def save_json(path, value):
    with path.open("x", encoding="utf-8") as stream:
        json.dump(value, stream, ensure_ascii=False, sort_keys=True, indent=2)
        stream.write("\n")


def repo_path(value):
    path = Path(value).resolve()
    path.relative_to(ROOT)
    return path


def statements(sql):
    """Use SQLite's parser-aware completeness API, including trigger bodies."""
    start = 0
    for index, character in enumerate(sql):
        if character == ";" and sqlite3.complete_statement(sql[start:index + 1]):
            statement = sql[start:index + 1].strip()
            if statement:
                yield statement
            start = index + 1
    tail = sql[start:].strip()
    if tail:
        if not sqlite3.complete_statement(tail + ";"):
            raise ValueError("incomplete SQL script")
        yield tail


def sqlite_schema(path):
    # SQLite has no INCLUDE and no exact DECIMAL or DATE storage class. Store
    # cents/day ordinals as INTEGER and do not compare type-specific SQL.
    sql = path.read_text(encoding="utf-8")
    sql = sql.replace("DECIMAL(18,2)", "BIGINT").replace("created DATE", "created BIGINT")
    return re.sub(r"\(([^;]+)\) INCLUDE\(([^;]+)\)", r"(\1,\2)", sql)


def batches(directory, table, columns, native_types=False):
    with (directory / f"{table}.csv").open(encoding="utf-8", newline="") as stream:
        reader = csv.reader(stream, strict=True)
        if next(reader) != [name for name, _ in columns]:
            raise ValueError(f"CSV header mismatch: {table}")
        batch = []
        for row in reader:
            if len(row) != len(columns):
                raise ValueError(f"CSV arity mismatch: {table}")
            parsed = []
            for (_, kind), value in zip(columns, row):
                cell = dataset.parse_cell(kind, value)
                if cell is not None and kind == "DATE" and not native_types:
                    cell = (cell - dataset.EPOCH).days
                elif cell is not None and kind == "DECIMAL(18,2)" and native_types:
                    cell = Decimal(cell).scaleb(-2)
                parsed.append(cell)
            batch.append(tuple(parsed))
            if len(batch) == BATCH_ROWS:
                yield batch
                batch = []
        if batch:
            yield batch


def configure_sqlite(connection, memory=False):
    connection.execute("PRAGMA foreign_keys=ON")
    connection.execute("PRAGMA locking_mode=EXCLUSIVE")
    connection.execute("PRAGMA synchronous=FULL")
    connection.execute("PRAGMA journal_mode=MEMORY" if memory else "PRAGMA journal_mode=DELETE")
    return {name: connection.execute(f"PRAGMA {name}").fetchone()[0] for name in ("foreign_keys", "locking_mode", "synchronous", "journal_mode", "page_size", "cache_size", "temp_store")}


def preload_sqlite(directory, manifest, destination):
    if destination.exists():
        raise FileExistsError(destination)
    with closing(sqlite3.connect(destination, isolation_level=None)) as connection:
        options = configure_sqlite(connection)
        connection.executescript(sqlite_schema(directory / "schema.sql"))
        connection.execute("BEGIN")
        try:
            for table in manifest["load_order"]:
                columns = manifest["tables"][table]["columns"]
                sql = f"INSERT INTO {table} VALUES({','.join('?' for _ in columns)})"
                for batch in batches(directory, table, columns):
                    connection.executemany(sql, batch)
            connection.execute("COMMIT")
        except BaseException:
            connection.execute("ROLLBACK")
            raise
        findings = connection.execute("PRAGMA integrity_check").fetchall()
        if findings != [("ok",)]:
            raise ValueError(f"SQLite preload integrity: {findings}")
        if connection.execute("PRAGMA foreign_key_check").fetchone() is not None:
            raise ValueError("SQLite preload foreign key violation")
        return options


def result_digest(connection, sql, *, hash_results=True, duckdb=False):
    digest = hashlib.sha256(PREFIX) if hash_results else None
    rows = 0
    for statement in statements(sql):
        # The DuckDB relation API returns None for commands without query rows.
        # Its execute() API exposes a synthetic Count column, indistinguishable
        # by label from a user SELECT or DML RETURNING column named "Count".
        cursor = connection.sql(statement) if duckdb else connection.execute(statement)
        description = None if cursor is None else cursor.description
        if digest is not None:
            digest.update(b"S" + struct.pack("<Q", len(description) if description is not None else 0))
        if description is not None:
            while True:
                batch = cursor.fetchmany(BATCH_ROWS)
                if not batch:
                    break
                rows += len(batch)
                if digest is not None:
                    for row in batch:
                        digest.update(b"R")
                        for cell in row:
                            if cell is None:
                                digest.update(b"N")
                            elif isinstance(cell, (bool, int)):
                                digest.update(b"I" + struct.pack("<q", cell))
                            elif isinstance(cell, Decimal):
                                coefficient = cell * 100
                                if coefficient != coefficient.to_integral_value():
                                    raise ValueError("non-scale-two decimal result")
                                digest.update(b"I" + struct.pack("<q", int(coefficient)))
                            elif isinstance(cell, date):
                                digest.update(b"I" + struct.pack("<q", (cell - dataset.EPOCH).days))
                            elif isinstance(cell, float):
                                digest.update(b"F" + struct.pack("<d", cell))
                            elif isinstance(cell, (str, bytes)):
                                encoded = cell.encode("utf-8") if isinstance(cell, str) else cell
                                digest.update((b"T" if isinstance(cell, str) else b"B") + struct.pack("<Q", len(encoded)) + encoded)
                            else:
                                raise TypeError(f"unsupported result type: {type(cell).__name__}")
    return {"rows": rows, "checksum": digest.hexdigest() if digest is not None else None}


def oracle(connection, case):
    for statement in statements(case.setup):
        connection.execute(statement)
    # Failed cases discard their private fixture connection; running teardown
    # there could mask the initiating failure or exceed the same deadline.
    result = result_digest(connection, case.measured)
    for statement in statements(case.teardown):
        connection.execute(statement)
    return result
