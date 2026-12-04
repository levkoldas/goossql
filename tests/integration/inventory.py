#!/usr/bin/env python3
"""PDF section 28 inventory acceptance, using only a copied public SDK.

This is an executable acceptance scenario, not a claim of native qualification.
The native mode must fail if the backend is unqualified. Actual process-boundary
interruption coverage is driven by the parent's physical qualification harness
through the documented create/place/reconcile CLI, never synthetic fault flags.

The copied C scenario requires exact transaction effects: a failed multirow
CHECK update rolls back its implicit transaction in AUTOCOMMIT, but only its
statement inside BEGIN, preserving an earlier uncommitted write. A deferred
foreign-key failure at COMMIT must instead leave the transaction open.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "validation" / "decoder"))
import page as current_page

QUERIES = [
    "SELECT id,sku,stock,initial_stock,price_cents,active,category FROM products ORDER BY id",
    "SELECT id,operation_uuid,product_id,quantity,unit_price_cents,total,note,receipt FROM orders ORDER BY id",
    "SELECT id,order_id,product_id,delta,operation_uuid FROM stock_movements ORDER BY id",
    "SELECT o.id,p.sku,o.total,SUM(o.total) OVER (PARTITION BY p.category ORDER BY o.id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW) AS running_total FROM orders o JOIN products p ON p.id=o.product_id ORDER BY o.id",
]
TAGS = {"BOOLEAN": 1, "BIGINT": 2, "TEXT": 5, "BLOB": 6}
UUID1 = "00000000-0000-0000-0000-000000000001"
UUID20 = "00000000-0000-0000-0000-000000000020"
EXPECTED_ROWS = [
    [[1, "widget", 98, 100, 1251, True, "hardware"],
     [2, "cable", 50, 50, 201, False, "electrical"],
     [20, "repair", 9, 10, 300, True, "repair"]],
    [[1, UUID1, 1, 2, 1250, 2500, None, "0x00ff"],
     [20, UUID20, 20, 1, 300, 300, None, None]],
    [[1, 1, 1, -2, UUID1], [20, 20, 20, -1, UUID20]],
    [[1, "widget", 2500, 2500], [20, "repair", 300, 300]],
]
EXPECTED_COLUMNS = [
    [("id", 2), ("sku", 5), ("stock", 2), ("initial_stock", 2), ("price_cents", 2), ("active", 1), ("category", 5)],
    [("id", 2), ("operation_uuid", 5), ("product_id", 2), ("quantity", 2), ("unit_price_cents", 2), ("total", 2), ("note", 5), ("receipt", 6)],
    [("id", 2), ("order_id", 2), ("product_id", 2), ("delta", 2), ("operation_uuid", 5)],
    [("id", 2), ("sku", 5), ("total", 2), ("running_total", 2)],
]


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def run(command, *, env=None, input_text=None):
    result = subprocess.run([str(arg) for arg in command], input=input_text, text=True,
                            env=env, capture_output=True)
    if result.returncode:
        raise RuntimeError(f"command failed ({result.returncode}): {command}\n{result.stdout}{result.stderr}")
    return result.stdout


def typed_wire(documents):
    """Normalize shell JSON with public descriptors; preserve NULL and byte types."""
    lines = []
    require(len(documents) == len(QUERIES), "result-set count")
    for q, doc in enumerate(documents):
        require(doc["format"] == "goossql-json-1", "shell wire revision")
        columns = doc["columns"]
        require([(c["name"], TAGS[c["type"]]) for c in columns] == EXPECTED_COLUMNS[q], "typed column order")
        require(doc["rows"] == EXPECTED_ROWS[q], "ordered inventory data")
        lines.append(f"Q\t{q}")
        for column in columns:
            lines.append("C\t{}\t{}\t{}\t{}".format(TAGS[column["type"]], column["precision"],
                         column["scale"], column["name"].encode("utf-8").hex()))
        for row in doc["rows"]:
            require(len(row) == len(columns), "row width")
            values = []
            for value, column in zip(row, columns):
                tag = TAGS[column["type"]]
                if value is None:
                    values.append("N")
                elif tag in (1, 2):
                    require(type(value) is (bool if tag == 1 else int), "integer/boolean distinction")
                    values.append(f"I{int(value)}")
                elif tag == 5:
                    require(type(value) is str, "TEXT type")
                    values.append("X" + value.encode("utf-8").hex())
                else:
                    require(type(value) is str and value.startswith("0x"), "BLOB type")
                    values.append("X" + bytes.fromhex(value[2:]).hex())
            lines.append("R\t" + "\t".join(values))
    return "\n".join(lines) + "\n"


def compare_reports(project, shell, path):
    env = dict(os.environ, INVENTORY_DATABASE=str(path))
    independent_c = run([project / "inventory-report"], env=env)
    goose = run([project / "inventory-goose-report"], env=env)
    require(goose == independent_c, "Goose/C typed ordered reports differ")
    output = run([shell, "--read-only", "--json", path, "-"], input_text=";\n".join(QUERIES) + ";\n")
    documents = [json.loads(line) for line in output.splitlines()]
    require(typed_wire(documents) == independent_c, "shell/C typed ordered reports differ")
    return independent_c


def artifacts(directory):
    """Only an ordinary persistent namespace lock may be added on rejection."""
    return {str(p.relative_to(directory)): p.read_bytes() for p in directory.rglob("*") if p.is_file()}


def identity_negatives(project, source, work):
    image = source.read_bytes()
    require(len(image) >= current_page.PAGE_BYTES and len(image) % current_page.PAGE_BYTES == 0, "current file page length")
    # PDF sections 15/30 identity envelope; checksum uses the independent decoder's
    # existing RFC 3720 CRC32C oracle, not the production encoder.
    mutations = [("format", 72, 4), ("sql", 96, 4), ("catalog", 100, 4),
                 ("key", 104, 4), ("checksum", 108, 4), ("registry", 112, 16)]
    for name, offset, width in mutations:
        directory = work / ("negative-" + name)
        directory.mkdir()
        target = directory / "inventory.gs"
        changed = bytearray(image)
        if width == 4:
            old, = struct.unpack_from("<I", changed, offset)
            struct.pack_into("<I", changed, offset, old ^ 0x80000000)
        else:
            changed[offset] ^= 0x80
        changed[:4096] = current_page.seal_page(changed[:4096])
        target.write_bytes(changed)
        require(struct.unpack_from("<I", changed, 32)[0] == current_page.page_checksum(changed[:4096]), "correct negative checksum")
        before = artifacts(directory)
        run([project / "inventory", "reject-format", target])
        after = artifacts(directory)
        require(all(after.get(name) == contents for name, contents in before.items()), "format rejection changed existing artifact bytes/names")
        # Permit only the engine's documented lock artifact, not an unrecognized
        # recovery/publication name. Read the current contract's suffix below.
        allowed = {target.name + ".gslock"}
        require(set(after) - set(before) <= allowed, "format rejection published unexpected artifact")


def fresh_project(args, work):
    sdk = work / "sdk"
    (sdk / "include").mkdir(parents=True)
    (sdk / "lib").mkdir()
    for name in ("goossql.h", "goossql_types.h", "goossql_host.h", "goossql_arrow.h"):
        shutil.copyfile(args.sdk_include / name, sdk / "include" / name)
    library = sdk / "lib" / args.sdk_library.name
    shutil.copyfile(args.sdk_library, library)
    project = work / "consumer"
    project.mkdir()
    for name in ("inventory.c", "report.c", "report.goose", "Makefile"):
        shutil.copyfile(ROOT / "examples" / "inventory" / name, project / name)
    targets = ["all"] + (["goose-report"] if args.mode == "native" else [])
    run(["make", "-C", project, "SDK_INCLUDE=" + str(sdk / "include"),
         "SDK_LIBRARY=" + str(library), "GOOSE=" + str(args.goose), *targets])
    return project


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=("memory", "native"), required=True)
    parser.add_argument("--sdk-include", type=Path, default=ROOT / "include")
    parser.add_argument("--sdk-library", type=Path, default=ROOT / "build/public/libgoossql.a")
    parser.add_argument("--goose", type=Path, default=ROOT / "build/tools/goose-v2026.5/goose")
    parser.add_argument("--shell", type=Path, default=ROOT / "build/public/goossql")
    parser.add_argument("--output", type=Path, required=True, help="new, nonexistent directory for project, databases and evidence")
    args = parser.parse_args()
    args.sdk_include = args.sdk_include.resolve()
    args.sdk_library = args.sdk_library.resolve()
    args.goose = args.goose.resolve()
    args.shell = args.shell.resolve()
    args.output.mkdir(parents=True, exist_ok=False)
    project = fresh_project(args, args.output.resolve())
    if args.mode == "memory":
        run([project / "inventory", "memory"])
        print("Inventory memory SQL/transaction-effects/provider/Arrow scenario passed; no native durability claim.")
        return
    paths = []
    for name in ("source", "backup", "restore", "compact"):
        directory = args.output.resolve() / name
        directory.mkdir()
        paths.append(directory / "inventory.gs")
    run([project / "inventory", "native", *paths])
    reference = None
    for path in paths:
        report = compare_reports(project, args.shell, path)
        (path.parent / "typed-report.tsv").write_text(report, encoding="utf-8")
        if reference is None:
            reference = report
        require(report == reference, "backup/restore/compaction changed typed ordered results")
    identity_negatives(project, paths[0], args.output.resolve())
    print("Inventory native SQL/transaction-effects/provider/Arrow/backup/restore/compaction/identity scenario passed.")
    print("Commit/recovery process-boundary qualification is separate: run the real physical harness with this project's create/place/reconcile CLI.")


if __name__ == "__main__":
    main()
