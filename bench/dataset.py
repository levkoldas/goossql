#!/usr/bin/env python3
"""PDF §26: seeded application data and an independently readable typed digest.

MT19937/range sampling: https://docs.python.org/3/library/random.html
The Python revision is recorded because randrange sequences are version-specific.
The integer-only Zipf-like sampler chooses a logarithmic bucket uniformly, then
an integer uniformly within its FULL power-of-two extent, rejecting ranks above
the domain. This avoids overweighting a partial last bucket. Accepted density
is piecewise proportional to 1/rank within a factor of two, not exact Zipf.
Generation/verification are O(encoded bytes + rows) expected time and
O(max row bytes) scratch; rank sampling accepts at least half its proposals.

CSV has a header, RFC-style quoting, LF records, UTF-8, \\N for NULL, 0x-hex BLOBs,
and fixed-two-place DECIMALs. A typed SHA-256 starts with the canonical JSON
[table, columns] after b'goossql-benchmark-v1\\0'. Each row starts with b'R';
each cell is NULL b'\\0', or b'\\1', u64LE byte length, payload. Payloads are
signed i64LE integers, signed i128LE decimal coefficients (scale 2), UTF-8 text,
raw blobs, or signed i32LE DATE days since 1970-01-01. Schema is in the prefix.
No measurement or hardware/SQL qualification claim is made by this generator.
"""
import argparse
from contextlib import ExitStack
import csv
from datetime import date, timedelta
import hashlib
import json
from pathlib import Path
import platform
import random
import sys

TABLES = {
    "customers": [("id", "BIGINT"), ("region", "BIGINT"), ("name", "TEXT"), ("note", "TEXT")],
    "products": [("id", "BIGINT"), ("category", "BIGINT"), ("price", "DECIMAL(18,2)"), ("name", "TEXT"), ("payload", "BLOB")],
    "orders": [("id", "BIGINT"), ("customer_id", "BIGINT"), ("created", "DATE"), ("total", "DECIMAL(18,2)")],
    "order_lines": [("order_id", "BIGINT"), ("line_no", "BIGINT"), ("product_id", "BIGINT"), ("quantity", "BIGINT"), ("unit_price", "DECIMAL(18,2)")],
    "stock_movements": [("id", "BIGINT"), ("product_id", "BIGINT"), ("order_id", "BIGINT"), ("quantity", "BIGINT"), ("note", "TEXT")],
    "empty_rows": [("id", "BIGINT"), ("payload", "TEXT")],
}
SCHEMA = """CREATE TABLE customers(id BIGINT PRIMARY KEY,region BIGINT NOT NULL,name TEXT NOT NULL,note TEXT);
CREATE TABLE products(id BIGINT PRIMARY KEY,category BIGINT NOT NULL,price DECIMAL(18,2) NOT NULL,name TEXT NOT NULL,payload BLOB);
CREATE TABLE orders(id BIGINT PRIMARY KEY,customer_id BIGINT NOT NULL REFERENCES customers(id),created DATE NOT NULL,total DECIMAL(18,2) NOT NULL);
CREATE TABLE order_lines(order_id BIGINT NOT NULL REFERENCES orders(id),line_no BIGINT NOT NULL,product_id BIGINT NOT NULL REFERENCES products(id),quantity BIGINT NOT NULL,unit_price DECIMAL(18,2) NOT NULL,PRIMARY KEY(order_id,line_no));
CREATE TABLE stock_movements(id BIGINT PRIMARY KEY,product_id BIGINT NOT NULL REFERENCES products(id),order_id BIGINT REFERENCES orders(id),quantity BIGINT NOT NULL,note TEXT);
CREATE TABLE empty_rows(id BIGINT PRIMARY KEY,payload TEXT);
CREATE INDEX orders_by_customer ON orders(customer_id,id) INCLUDE(created,total);
CREATE INDEX products_by_category ON products(category,price) INCLUDE(name);
CREATE INDEX lines_by_product ON order_lines(product_id,order_id);
CREATE INDEX movements_by_product ON stock_movements(product_id,id);
"""
EPOCH = date(1970, 1, 1)
NULL = "\\N"


def file_digest(path):
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1048576), b""):
            digest.update(block)
    return digest.hexdigest()


def typed_digest(table):
    prefix = json.dumps([table, TABLES[table]], ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(b"goossql-benchmark-v1\0" + prefix)


def payload(kind, value):
    if kind == "BIGINT":
        return value.to_bytes(8, "little", signed=True)
    if kind == "DECIMAL(18,2)":
        return value.to_bytes(16, "little", signed=True)
    if kind == "DATE":
        return (value - EPOCH).days.to_bytes(4, "little", signed=True)
    if kind == "BLOB":
        return value
    if kind == "TEXT":
        return value.encode("utf-8")
    raise ValueError(f"unsupported dataset type: {kind}")


def add_row(digest, columns, row):
    if len(columns) != len(row):
        raise ValueError("dataset row arity")
    digest.update(b"R")
    for (_, kind), value in zip(columns, row):
        if value is None:
            digest.update(b"\0")
        else:
            encoded = payload(kind, value)
            digest.update(b"\1" + len(encoded).to_bytes(8, "little") + encoded)


def csv_cell(kind, value):
    if value is None:
        return NULL
    if kind == "DECIMAL(18,2)":
        sign = "-" if value < 0 else ""
        magnitude = abs(value)
        return f"{sign}{magnitude // 100}.{magnitude % 100:02d}"
    if kind == "BLOB":
        return "0x" + value.hex()
    if value == NULL:
        raise ValueError("TEXT collides with the explicit NULL token")
    return str(value)


def parse_cell(kind, value):
    if value == NULL:
        return None
    if kind == "BIGINT":
        return int(value)
    if kind == "DECIMAL(18,2)":
        whole, fraction = value.split(".")
        if len(fraction) != 2 or not fraction.isascii() or not fraction.isdigit():
            raise ValueError("noncanonical decimal scale")
        return (-1 if whole.startswith("-") else 1) * (abs(int(whole)) * 100 + int(fraction))
    if kind == "DATE":
        return date.fromisoformat(value)
    if kind == "BLOB":
        if not value.startswith("0x"):
            raise ValueError("BLOB must use canonical 0x-prefixed hex")
        return bytes.fromhex(value[2:])
    if kind == "TEXT":
        return value
    raise ValueError(f"unsupported dataset type: {kind}")


def generate(output, rows, seed, distribution):
    if rows < 100 or not 0 <= seed < 2**64:
        raise ValueError("rows must be >=100; seed must be an unsigned 64-bit integer")
    output.mkdir()
    rng = random.Random(seed)
    customers = max(1, rows // 1000)
    products = max(1, rows // 1000)
    orders = rows // 10
    lines = (rows - customers - products - orders) // 2
    movements = rows - customers - products - orders - lines
    long_text = "商🌲é" * 1024
    long_blob = bytes(range(256)) * 64
    counts = dict.fromkeys(TABLES, 0)
    digests = {table: typed_digest(table) for table in TABLES}

    def key(count):
        if distribution == "uniform":
            return rng.randrange(count) + 1
        while True:
            bucket = rng.randrange(count.bit_length())
            lower = 1 << bucket
            rank = rng.randrange(lower, lower * 2)
            if rank <= count:
                return rank

    def price(product):
        return (product * 7919 + 17) % 100000 + 1

    with ExitStack() as stack:
        writers = {}
        for table, columns in TABLES.items():
            stream = stack.enter_context((output / f"{table}.csv").open("x", encoding="utf-8", newline=""))
            writers[table] = csv.writer(stream, lineterminator="\n")
            writers[table].writerow([name for name, _ in columns])

        def emit(table, row):
            add_row(digests[table], TABLES[table], row)
            writers[table].writerow([csv_cell(kind, value) for (_, kind), value in zip(TABLES[table], row)])
            counts[table] += 1

        for ident in range(1, customers + 1):
            emit("customers", (ident, ident % 64, f"客户,{ident}", None if ident % 13 == 0 else long_text if ident % 97 == 0 else f"note \"{ident}\"\né"))
        for ident in range(1, products + 1):
            emit("products", (ident, ident % 64, price(ident), f"商品 {ident}", None if ident % 13 == 0 else long_blob if ident % 97 == 0 else ident.to_bytes(8, "little")))
        line_id = 0
        for ident in range(1, orders + 1):
            detail = []
            for ordinal in range(1, lines // orders + (ident <= lines % orders) + 1):
                product = key(products)
                quantity = rng.randrange(1, 10)
                detail.append((ident, ordinal, product, quantity, price(product)))
            emit("orders", (ident, key(customers), date(2020, 1, 1) + timedelta(days=rng.randrange(2192)), sum(row[3] * row[4] for row in detail)))
            for row in detail:
                line_id += 1
                emit("order_lines", row)
                emit("stock_movements", (line_id, row[2], ident, -row[3], None if line_id % 13 == 0 else f"sale {line_id} é"))
        if movements > lines:
            emit("stock_movements", (line_id + 1, 1, None, 1, "opening adjustment"))
    if sum(counts.values()) != rows:
        raise ValueError("dataset row count mismatch")
    (output / "schema.sql").write_text(SCHEMA, encoding="utf-8")
    manifest = {
        "version": 1, "rows": rows, "seed": seed, "distribution": distribution,
        "python": sys.version, "implementation": platform.python_implementation(),
        "generator_sha256": file_digest(Path(__file__)),
        "schema_sha256": file_digest(output / "schema.sql"),
        "logical_digest": "SHA-256 typed row stream v1; see dataset.py docstring",
        "csv": {"encoding": "UTF-8", "header": True, "null": NULL, "blob": "0x-prefixed hex", "decimal_scale": 2},
        "load_order": list(TABLES),
        "tables": {table: {"columns": columns, "rows": counts[table], "typed_sha256": digests[table].hexdigest(), "csv_sha256": file_digest(output / f"{table}.csv")} for table, columns in TABLES.items()},
    }
    with (output / "manifest.json").open("x", encoding="utf-8") as stream:
        json.dump(manifest, stream, ensure_ascii=False, sort_keys=True, indent=2)
        stream.write("\n")
    return manifest


def verify(output):
    manifest = json.loads((output / "manifest.json").read_text(encoding="utf-8"))
    if manifest["version"] != 1 or set(manifest["tables"]) != set(TABLES) or manifest["load_order"] != list(TABLES):
        raise ValueError("dataset manifest contract")
    if file_digest(output / "schema.sql") != manifest["schema_sha256"]:
        raise ValueError("schema checksum mismatch")
    total = 0
    for table, columns in TABLES.items():
        expected = manifest["tables"][table]
        if expected["columns"] != [list(column) for column in columns]:
            raise ValueError(f"column contract: {table}")
        path = output / f"{table}.csv"
        if file_digest(path) != expected["csv_sha256"]:
            raise ValueError(f"CSV checksum mismatch: {table}")
        digest = typed_digest(table)
        count = 0
        with path.open(encoding="utf-8", newline="") as stream:
            reader = csv.reader(stream, strict=True)
            if next(reader) != [name for name, _ in columns]:
                raise ValueError(f"CSV header: {table}")
            for row in reader:
                if len(row) != len(columns):
                    raise ValueError(f"CSV arity: {table}")
                add_row(digest, columns, [parse_cell(kind, value) for (_, kind), value in zip(columns, row)])
                count += 1
        if count != expected["rows"] or digest.hexdigest() != expected["typed_sha256"]:
            raise ValueError(f"typed logical checksum mismatch: {table}")
        total += count
    if total != manifest["rows"]:
        raise ValueError("total row count mismatch")
    return manifest


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("operation", choices=("generate", "verify"))
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--rows", type=int, default=1000000)
    parser.add_argument("--seed", type=int, default=20261114)
    parser.add_argument("--distribution", choices=("uniform", "zipf-like"), default="uniform")
    args = parser.parse_args()
    output = args.output.resolve()
    if Path(__file__).resolve().parents[1] not in output.parents:
        parser.error("output must be inside this repository")
    manifest = generate(output, args.rows, args.seed, args.distribution) if args.operation == "generate" else verify(output)
    print(json.dumps({"operation": args.operation, "rows": manifest["rows"], "distribution": manifest["distribution"], "output": str(output)}))


if __name__ == "__main__":
    main()
