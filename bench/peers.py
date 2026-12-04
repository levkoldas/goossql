#!/usr/bin/env python3
"""Pinned repository-only peers. Frontend-inclusive timings are never C baselines.

Provision with: python3 bench/peers.py install --tools build/tools/benchmark-peers
URLs and SHA256 pins are checked before extraction; no pip/global installs.
"""
import argparse
from contextlib import closing
import json
from pathlib import Path
import platform
import re
import resource
import struct
import sys
import time
import urllib.request
import zipfile

import dataset
from support import ROOT, batches, repo_path, result_digest, save_json, statements

LOCK = Path(__file__).with_name("peers.lock.json")


def pins():
    return json.loads(LOCK.read_text(encoding="utf-8"))


def download(pin, destination):
    with urllib.request.urlopen(pin["url"], timeout=120) as source, destination.open("xb") as target:
        while block := source.read(1048576):
            target.write(block)
    if dataset.file_digest(destination) != pin["sha256"]:
        raise ValueError(f"peer artifact digest mismatch: {destination}")


def install(tools):
    tools.mkdir(parents=True, exist_ok=True)
    registry = pins()
    for name in ("duckdb", "h2"):
        pin = registry[name]
        artifact = tools / Path(pin["url"]).name
        if not artifact.exists():
            download(pin, artifact)
        if dataset.file_digest(artifact) != pin["sha256"]:
            raise ValueError(f"pinned peer content mismatch: {artifact}")
        if name == "duckdb":
            if sys.implementation.name != "cpython" or sys.version_info[:2] != (3, 14) or platform.system() != "Linux" or platform.machine() != "x86_64":
                raise ValueError("pinned DuckDB wheel requires CPython 3.14 Linux x86_64")
            destination = tools / "duckdb"
            destination.mkdir()
            with zipfile.ZipFile(artifact) as archive:
                for item in archive.infolist():
                    (destination / item.filename).resolve().relative_to(destination.resolve())
                archive.extractall(destination)
    save_json(tools / "installed.json", {"pins": registry, "python": sys.version})


def check_tools(tools, backend):
    pin = pins()[backend]
    artifact = tools / Path(pin["url"]).name
    if not artifact.is_file() or dataset.file_digest(artifact) != pin["sha256"]:
        raise ValueError(f"missing/content-mismatched pinned {backend} artifact: {artifact}")
    return artifact


def peer_schema(directory):
    return re.sub(r"\(([^;]+)\) INCLUDE\(([^;]+)\)", r"(\1,\2)", (directory / "schema.sql").read_text(encoding="utf-8"))


def write_h2_input(directory, manifest, destination):
    def text(stream, value):
        encoded = value.encode("utf-8")
        stream.write(struct.pack(">I", len(encoded)))
        stream.write(encoded)
    with destination.open("xb") as stream:
        stream.write(struct.pack(">I", len(manifest["load_order"])))
        for table in manifest["load_order"]:
            columns = manifest["tables"][table]["columns"]
            text(stream, table)
            stream.write(struct.pack(">I", len(columns)))
            for _, kind in columns:
                text(stream, kind)
            stream.write(struct.pack(">Q", manifest["tables"][table]["rows"]))
            for batch in batches(directory, table, columns):
                for row in batch:
                    for (_, kind), value in zip(columns, row):
                        stream.write(b"\0" if value is None else b"\1")
                        if value is None:
                            continue
                        if kind in ("BIGINT", "DECIMAL(18,2)", "DATE"):
                            stream.write(struct.pack(">q", value))
                        else:
                            encoded = value.encode("utf-8") if kind == "TEXT" else value
                            stream.write(struct.pack(">I", len(encoded)))
                            stream.write(encoded)


def duckdb_run(args):
    artifact = check_tools(args.tools, "duckdb")
    location = args.tools / "duckdb"
    # Verify every extracted module against the pinned wheel, not just its version.
    with zipfile.ZipFile(artifact) as archive:
        for item in archive.infolist():
            if not item.is_dir() and (location / item.filename).read_bytes() != archive.read(item):
                raise ValueError(f"DuckDB extracted content mismatch: {item.filename}")
    sys.path.insert(0, str(location))
    import duckdb
    if duckdb.__version__ != pins()["duckdb"]["version"]:
        raise ValueError("DuckDB version mismatch")
    manifest = json.loads((args.dataset / "manifest.json").read_text())
    fields = args.workload.read_text(encoding="utf-8").rstrip("\n").split("\t")
    name, setup, measured, teardown = fields
    if measured.startswith("@"):
        raise ValueError("DuckDB frontend adapter cannot impersonate native operation/embedding API")
    database = ":memory:" if args.mode == "memory" else str(args.database)
    config = {"threads": "1", "temp_directory": str(args.output.parent / "duckdb-temp"), "autoinstall_known_extensions": "false", "autoload_known_extensions": "false", "default_null_order": "NULLS_FIRST"}
    with closing(duckdb.connect(database=database, config=config)) as connection:
        for statement in statements(peer_schema(args.dataset)):
            connection.execute(statement)
        connection.execute("BEGIN")
        try:
            for table in manifest["load_order"]:
                columns = manifest["tables"][table]["columns"]
                for batch in batches(args.dataset, table, columns, native_types=True):
                    connection.executemany(f"INSERT INTO {table} VALUES({','.join('?' for _ in columns)})", batch)
            connection.execute("COMMIT")
        except BaseException:
            connection.execute("ROLLBACK")
            raise
        options = dict(connection.execute("SELECT name,value FROM duckdb_settings() ORDER BY name").fetchall())
        calibrations = []
        for _ in range(args.repetitions):
            start = time.perf_counter_ns()
            for _ in range(1000):
                connection.execute("SELECT 1").fetchall()
            calibrations.append(time.perf_counter_ns() - start)
        def execute_fixture():
            result_digest(connection, setup, hash_results=False, duckdb=True)
            try:
                return result_digest(connection, measured, duckdb=True)
            finally:
                result_digest(connection, teardown, hash_results=False, duckdb=True)
        expected = execute_fixture()
        samples = []
        for _ in range(args.repetitions):
            result_digest(connection, setup, hash_results=False, duckdb=True)
            start = time.perf_counter_ns()
            result_digest(connection, measured, hash_results=False, duckdb=True)
            samples.append(time.perf_counter_ns() - start)
            result_digest(connection, teardown, hash_results=False, duckdb=True)
            if execute_fixture() != expected:
                raise ValueError("DuckDB result changed across repetitions")
        record = {"name": name, "backend": "duckdb", "mode": args.mode, "status": "ok", "rawsamples_ns": samples, **expected,
                  "runtime_options": options, "frontend": "Python DB-API execute+bounded row drain, wrapper-inclusive; not native C performance",
                  "wrapper_calibration": {"case": "1000 execute/fetch SELECT 1 calls; includes engine work; no subtraction", "rawsamples_ns": calibrations},
                  "cache_state": {"engine": "warm after untimed validation", "os": "uncontrolled; preload warms OS; not cold"},
                  "durability": "non-durable memory" if args.mode == "memory" else "DuckDB default WAL synchronized transaction mode; different contract, not qualified hardware",
                  "metrics": {"process_peak_rss_bytes": resource.getrusage(resource.RUSAGE_SELF).ru_maxrss * 1024, "engine_live_bytes": None, "retained_bytes": None, "sync_count": None, "write_amplification": None},
                  "unavailable_metrics": "engine allocator peak, retained capacity, sync count and physical write amplification not instrumented by this Python binding"}
        with args.output.open("x", encoding="utf-8") as stream:
            stream.write(json.dumps(record, sort_keys=True) + "\n")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="action", required=True)
    provision = sub.add_parser("install")
    provision.add_argument("--tools", type=repo_path, required=True)
    run = sub.add_parser("duckdb")
    for name in ("tools", "dataset", "workload", "output", "database"):
        run.add_argument(f"--{name}", type=repo_path, required=True)
    run.add_argument("--mode", choices=("memory", "native"), required=True)
    run.add_argument("--repetitions", type=int, required=True)
    args = parser.parse_args()
    if args.action == "install":
        install(args.tools)
    else:
        duckdb_run(args)


if __name__ == "__main__":
    main()
