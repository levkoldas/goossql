#!/usr/bin/env python3
"""PDF section 28 inventory acceptance and independent read-only format check.

The memory and native scenarios use a copied public SDK. Read-only format
checks use the separately linked inventory CLI against independent fixtures.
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
import hashlib
import json
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT))
from validation.decoder import page as current_page
from validation.decoder.registry import registry_bytes
from validation.inventory_wire import expected_wire, typed_wire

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


def require(condition, message):
    if not condition:
        raise AssertionError(message)


def run(command, *, env=None, input_text=None):
    result = subprocess.run([str(arg) for arg in command], input=input_text, text=True,
                            env=env, capture_output=True)
    if result.returncode:
        raise RuntimeError(f"command failed ({result.returncode}): {command}\n{result.stdout}{result.stderr}")
    return result.stdout


def shell_wire(output):
    documents = [json.loads(line) for line in output.splitlines()]
    require(len(documents) == len(QUERIES), "result-set count")
    for document in documents:
        require(document["format"] == "goossql-json-1", "shell wire revision")
    return typed_wire(([(c["name"], TAGS[c["type"]], c["precision"], c["scale"])
                        for c in document["columns"]], document["rows"]) for document in documents)


def compare_reports(project, shell, path):
    env = dict(os.environ, INVENTORY_DATABASE=str(path))
    independent_c = run([project / "inventory-report"], env=env)
    goose = run([project / "inventory-goose-report"], env=env)
    expected = expected_wire(EXPECTED_ROWS)
    require(independent_c == expected, "C typed report differs from expected inventory")
    require(goose == expected, "Goose typed report differs from expected inventory")
    output = run([shell, "--read-only", "--json", path, "-"], input_text=";\n".join(QUERIES) + ";\n")
    require(shell_wire(output) == expected, "shell typed report differs from expected inventory")
    return independent_c


def artifacts(directory):
    """Only an ordinary persistent namespace lock may be added on rejection."""
    return {str(p.relative_to(directory)): p.read_bytes() for p in directory.rglob("*") if p.is_file()}


def identity_negatives(inventory, image, work):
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
        # Identity rejection must take precedence over even noticing recovery.
        # This is deliberately not a journal the current contract can parse.
        target.with_name(target.name + ".gsjournal").write_bytes(b"uninterpreted recovery artifact")
        require(struct.unpack_from("<I", changed, 32)[0] == current_page.page_checksum(changed[:4096]), "correct negative checksum")
        before = artifacts(directory)
        run([inventory, "reject-format", target])
        after = artifacts(directory)
        require(all(after.get(name) == contents for name, contents in before.items()), "format rejection changed existing artifact bytes/names")
        # Permit only the engine's documented lock artifact, not an unrecognized
        # recovery/publication name. Read the current contract's suffix below.
        allowed = {target.name + ".gslock"}
        require(set(after) - set(before) <= allowed, "format rejection published unexpected artifact")


def readonly_format(inventory, work):
    registry, fields = registry_bytes()
    revisions = [int(fields["revision." + field]) for field in ("format", "sql", "catalog", "key", "checksum")]
    size = current_page.PAGE_BYTES
    identity = struct.pack("<8sII16s4I16s", b"GOOSESQL", revisions[0], size,
                           bytes(range(1, 17)), *revisions[1:], hashlib.sha256(registry).digest()[:16])
    state = struct.pack("<8QI", 0, 2, current_page.NULL_PAGE, 3, 16, 0, 0, 0, revisions[1])
    image = b"".join((
        current_page.encode_common_page(current_page.Header(type_id=current_page.IDENTITY, page_id=0),
                                        identity.ljust(size - current_page.HEADER_BYTES, b"\0")),
        current_page.encode_common_page(current_page.Header(type_id=current_page.STATE, page_id=1),
                                        state.ljust(size - current_page.HEADER_BYTES, b"\0")),
        current_page.encode_common_page(current_page.Header(type_id=current_page.LEAF, page_id=2,
            flags=current_page.CATALOG_TREE, lower=current_page.HEADER_BYTES, upper=size)),
    ))
    positive = work / "current"
    positive.mkdir()
    path = positive / "inventory.gs"
    path.write_bytes(image)
    run([inventory, "inspect-empty", path])
    actual = artifacts(positive)
    require(actual.get(path.name) == image and set(actual) <= {path.name, path.name + ".gslock"},
            "readonly open changed the fixture or published unexpected files")
    identity_negatives(inventory, image, work)
    print("Readonly native format: independent empty image and six checksummed identity mismatches with untouched journal sidecars passed.")


def fresh_project(args, work):
    sdk = work / "sdk"
    (sdk / "include").mkdir(parents=True)
    (sdk / "lib").mkdir()
    for name in ("goossql.h", "goossql_types.h", "goossql_host.h", "goossql_arrow.h"):
        shutil.copyfile(args.sdk_include / name, sdk / "include" / name)
    library = sdk / "lib" / args.sdk_library.name
    shutil.copyfile(args.sdk_library, library)
    # Preserve the source package's relative paths to its native sidecar and
    # to the root-file import; the Goose program does not link the C SDK.
    for name in ("src", "platform", "include"):
        shutil.copytree(ROOT / name, work / name)
    project = work / "examples" / "inventory"
    project.mkdir(parents=True)
    for name in ("inventory.c", "report.c", "report.goose", "Makefile"):
        shutil.copyfile(ROOT / "examples" / "inventory" / name, project / name)
    run(["make", "-C", project, "SDK_INCLUDE=" + str(sdk / "include"),
         "SDK_LIBRARY=" + str(library), "GOOSE=" + str(args.goose), "all", "goose-report"])
    return project


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--mode", choices=("memory", "native", "readonly-format"), required=True)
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
    if args.mode == "readonly-format":
        readonly_format(ROOT / "examples/inventory/inventory", args.output.resolve())
        return
    project = fresh_project(args, args.output.resolve())
    if args.mode == "memory":
        run([project / "inventory", "memory"])
        actual = run([project / "inventory-goose-report", "--memory"])
        require(actual == expected_wire(EXPECTED_ROWS), "Goose package report differs from typed fixture")
        (args.output / "goose-typed-report.tsv").write_text(actual, encoding="utf-8")
        print("Copied C inventory scenario and independent Goose typed report passed in memory; no native durability claim.")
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
    identity_negatives(project / "inventory", paths[0].read_bytes(), args.output.resolve())
    print("Inventory native SQL/transaction-effects/provider/Arrow/backup/restore/compaction/identity scenario passed.")
    print("Commit/recovery process-boundary qualification is separate: run the real physical harness with this project's create/place/reconcile CLI.")


if __name__ == "__main__":
    main()
