#!/usr/bin/env python3
"""PDF §26 reproducible matrix; failures remain failures, never green skips.

Build the native driver first, then pass its build-time provenance. Output must
not exist and all tools/data/evidence live inside the repository. Default matrix
uses one million total application rows for each uniform and Zipf-like dataset.
No native qualification, durable-memory, cold-OS, or hardware claim is inferred.
"""
import argparse
from contextlib import closing
from dataclasses import replace
import fnmatch
import json
import math
import os
from pathlib import Path
import platform
import random
import resource
import shutil
import signal
import sqlite3
import subprocess
import sys
import time

import dataset
from build_metadata import identity
import peers
from support import ROOT, configure_sqlite, oracle, preload_sqlite, repo_path, save_json, statements
from workloads import corpus, write_tsv

SUCCESS = {"ok", "pass", "PASS"}


def distribution(samples):
    if not samples:
        return None
    ordered = sorted(samples)
    def percentile(q):
        position = (len(ordered) - 1) * q
        lower = int(position)
        upper = math.ceil(position)
        return ordered[lower] + (ordered[upper] - ordered[lower]) * (position - lower)
    return {"count": len(samples), "median_ns": percentile(.5), "p50_ns": percentile(.5), "p95_ns": percentile(.95), "p99_ns": percentile(.99), "method": "linear interpolation at (n-1)*q; small n does not establish tail confidence"}


def process(command, directory, timeout):
    """Sequential/exclusive child; wait4 reports this child's actual peak RSS."""
    start = time.monotonic_ns()
    with (directory / "stdout.log").open("xb") as stdout, (directory / "stderr.log").open("xb") as stderr:
        child = subprocess.Popen(command, cwd=ROOT, stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr, start_new_session=True)
        deadline = time.monotonic() + timeout
        timed_out = False
        while True:
            pid, status, usage = os.wait4(child.pid, os.WNOHANG)
            if pid:
                child.returncode = os.waitstatus_to_exitcode(status)
                break
            if time.monotonic() >= deadline:
                os.killpg(child.pid, signal.SIGKILL)
                _, status, usage = os.wait4(child.pid, 0)
                child.returncode = os.waitstatus_to_exitcode(status)
                timed_out = True
                break
            time.sleep(.01)
    return {"command": command, "cwd": str(ROOT), "returncode": child.returncode, "timed_out": timed_out,
            "elapsed_wall_ns": time.monotonic_ns() - start, "process_peak_rss_bytes": usage.ru_maxrss * 1024,
            "rss_scope": "entire child including startup/data load/validation; Linux wait4 high-water mark, not per-statement engine memory",
            "filesystem_blocks_in": usage.ru_inblock, "filesystem_blocks_out": usage.ru_oublock,
            "io_scope": "whole child block I/O operation counts, not sync count or physical write amplification"}


def check_record(record, case, backend, mode, repetitions, expected):
    if (record.get("name"), record.get("backend"), record.get("mode")) != (case.name, backend, mode):
        raise ValueError("driver result identity mismatch")
    status = record.get("status")
    limited = status == "expected_limit" and case.expected_error == "work_limit"
    if not limited and status not in SUCCESS:
        raise ValueError(f"driver reported {status}: {record.get('error', record.get('reason', 'see raw JSONL'))}")
    if not limited and case.expected_error:
        raise ValueError("bounded-work case returned normal success instead of the required limit")
    samples = record.get("rawsamples_ns")
    verified = record.get("verification_samples")
    if (record.get("repetitions_requested") != repetitions or not isinstance(samples, list) or
            len(samples) != repetitions or any(type(value) is not int or value < 0 for value in samples)):
        raise ValueError("missing/invalid raw timing samples")
    if not isinstance(verified, list) or len(verified) != len(samples):
        raise ValueError("missing/invalid per-repetition verification samples")
    for sample in verified:
        if (not isinstance(sample, dict) or any(type(sample.get(key)) is not int or sample[key] < 0
                                                for key in ("rows", "timed_rows")) or "checksum" not in sample):
            raise ValueError("missing/invalid timed or replayed row count/checksum")
    if limited:
        if record.get("checksum") is not None or any(sample["checksum"] is not None for sample in verified):
            raise ValueError("work-limit verification must not report a complete result checksum")
        return record
    if type(record.get("rows")) is not int or record["rows"] < 0 or not isinstance(record.get("checksum"), str) or len(record["checksum"]) != 64:
        raise ValueError("missing typed rows/checksum verification")
    for sample in verified:
        if sample["timed_rows"] != sample["rows"] or sample["rows"] != record["rows"] or sample["checksum"] != record["checksum"]:
            raise ValueError("timed drain or replayed verification changed across repetitions")
    if {"rows": record["rows"], "checksum": record["checksum"]} != expected:
        raise ValueError(f"independent oracle mismatch: expected {expected}, got rows={record['rows']} checksum={record['checksum']}")
    return record

def read_records(path, cases, backend, mode, repetitions, expected):
    with path.open(encoding="utf-8") as stream:
        records = {}
        for case, line in zip(cases, stream, strict=True):
            try:
                records[case.name] = check_record(json.loads(line), case, backend, mode, repetitions,
                                                  expected[case.name])
            except (ValueError, TypeError, KeyError) as error:
                raise ValueError(f"{case.name}: {error}") from error
    return records


def native_command(args, backend, mode, source, baseline, database, workload, output, repetitions):
    if backend == "sqlite":
        shutil.copyfile(baseline, database)
    return [str(args.driver), "--backend", backend, "--dataset", str(source), "--mode", mode,
            "--database", str(database), "--workloads", str(workload), "--output", str(output),
            "--repetitions", str(repetitions), "--build-metadata", str(args.build_metadata)]


def complete_result(result):
    result["rawsamples_ns"] = result["measurement"]["driver"].get("rawsamples_ns", [])
    result["distribution"] = distribution(result["rawsamples_ns"])
    calibration = result["measurement"]["driver"].get("wrapper_calibration")
    if calibration:
        result["wrapper_calibration"] = {**calibration, "distribution": distribution(calibration["rawsamples_ns"])}
    result["status"] = "PASS"


def benchmark_pairs(cases, backends, modes):
    """Classify only inherent non-comparables. Never infer away a runtime failure."""
    jobs, excluded = [], []
    for case in cases:
        for backend in dict.fromkeys(backends):
            for mode in dict.fromkeys(modes):
                reason = None
                if case.native_required and mode == "memory":
                    reason = "requires persistent storage; memory is not a substitute"
                elif backend == "sqlite" and not case.sqlite_comparable:
                    reason = ("Goose journal state/format has no SQLite equivalent" if case.family == "operations"
                              else "SQLite lacks the required exact DECIMAL/DATE type semantics")
                elif backend in ("duckdb", "h2") and (case.family == "embedding" or case.measured.startswith("@")):
                    reason = "frontend does not implement the required native API"
                elif backend == "duckdb" and not case.peer_scan_join:
                    reason = "outside the DuckDB scan/join/aggregation comparison"
                if reason is None:
                    jobs.append((case, backend, mode))
                else:
                    excluded.append({"name": case.name, "backend": backend, "mode": mode, "reason": reason})
    return jobs, excluded


def read_only_case(case):
    return (not case.setup and not case.teardown and
            all(sql.split(None, 1)[0].upper() == "SELECT" for sql in statements(case.measured)))

def batches(jobs, expected):
    """Group trusted SELECT-only corpus families; never share fixture mutations or native runs."""
    groups = {}
    ordered = []
    for case, backend, mode in jobs:
        if (backend in ("goose", "sqlite") and mode == "memory"
                and expected[case.name] is not None and read_only_case(case)):
            key = (backend, case.family)
            if key not in groups:
                groups[key] = []
                ordered.append((groups[key], backend, mode))
            groups[key].append(case)
        else:
            ordered.append(([case], backend, mode))
    return ordered



def expected_case(case):
    measured = case.measured
    if measured.startswith("@enginecold:"):
        measured = measured[len("@enginecold:"):]
    if measured.startswith("@operation:"):
        measured = measured.split(" ", 1)[1]
    elif measured.startswith("@embedding:bind "):
        measured = measured.split(" ", 1)[1].replace("?", "1")
    elif measured.startswith("@embedding:callback "):
        measured = measured.split(" ", 1)[1].replace("bench_identity(id)", "id")
    elif measured.startswith("@embedding:rowcopy "):
        measured = measured.split(" ", 1)[1]
    return replace(case, measured=measured)


def bounded_oracle(connection, case, timeout):
    deadline = time.monotonic() + timeout
    connection.set_progress_handler(lambda: time.monotonic() >= deadline, 1024)
    try:
        return oracle(connection, case)
    except sqlite3.OperationalError as error:
        if error.sqlite_errorcode == sqlite3.SQLITE_INTERRUPT:
            raise ValueError(f"SQLite oracle exceeded the predeclared {timeout:g}s deadline") from error
        raise
    finally:
        connection.set_progress_handler(None, 0)


def disk_files(directory):
    result = []
    for path in sorted(directory.rglob("*")):
        if path.is_file() and (path.name.endswith((".db", ".mv.db", ".wal", ".journal", ".backup")) or path.name.startswith("database")):
            stat = path.stat()
            result.append({"path": str(path.relative_to(directory)), "logical_bytes": stat.st_size, "allocated_bytes": stat.st_blocks * 512})
    return result


def case_result(case, backend, mode):
    return {"name": case.name, "family": case.family, "backend": backend, "mode": mode, "status": "FAIL", "adaptation": case.adaptation,
              "comparison_class": "native C" if backend in ("goose", "sqlite") else "separate frontend-inclusive measurement, not native engine ranking",
              "cache_state": {"engine": "requested connection-reopened query; success requires actual native reopen; catalog/configuration may warm pages" if case.measured.startswith("@enginecold:") else "warm after untimed verification; no engine-cold measurement", "os": "uncontrolled; dataset preload warms OS; no OS-cold measurement"},
              "unavailable_metrics": {"cold_os": "cache eviction not performed or proven", "hardware_qualification": "not established by benchmarks"},
              "metric_definitions": {"sync_operations": "actual instrumented file/directory fsync attempts, including failed attempts; never inferred from time or block I/O",
                                     "logical_mutation_bytes": "canonical NEW image bytes per successfully applied INSERT/UPDATE and OLD per DELETE; trigger/cascade and later-rolled-back work included, coalesced actions excluded",
                                     "write_amplification": "actual native_write_bytes/logical_mutation_bytes only when instrumented and denominator>0; otherwise unavailable, never zero; native API transfer amplification, not physical-device amplification"}}


def run_cases(args, cases, backend, mode, directory, source, baseline, h2_input, h2_schema, expected):
    directory.mkdir()
    workload = directory / "workload.tsv"
    write_tsv(workload, cases)
    results = [case_result(case, backend, mode) for case in cases]
    shared = len(cases) > 1
    phases = {}
    try:
        for case in cases:
            if expected[case.name] is None and not case.expected_error:
                raise ValueError("independent correctness oracle unavailable; refusing timing")
        for phase, repetitions in (("preflight", 1), ("measurement", args.repetitions)):
            target = directory / phase
            target.mkdir()
            database = target / "database.db"
            output = target / "raw.jsonl"
            if backend in ("goose", "sqlite"):
                command = native_command(args, backend, mode, source, baseline, database, workload, output, repetitions)
            elif backend == "duckdb":
                peers.check_tools(args.peer_tools, "duckdb")
                command = [sys.executable, str(ROOT / "bench/peers.py"), "duckdb", "--tools", str(args.peer_tools), "--dataset", str(source), "--mode", mode, "--database", str(database), "--workload", str(workload), "--output", str(output), "--repetitions", str(repetitions)]
            else:
                jar = peers.check_tools(args.peer_tools, "h2")
                if args.java is None:
                    raise ValueError("prerequisite FAIL: supply a repository-contained JDK with --java")
                url = "jdbc:h2:mem:" if mode == "memory" else f"jdbc:h2:file:{database}"
                url += ";WRITE_DELAY=0;DB_CLOSE_ON_EXIT=FALSE"
                command = [str(args.java), "-XX:-UsePerfData", f"-Djava.io.tmpdir={target}", "--class-path", str(jar), str(ROOT / "bench/H2Bench.java"), url, str(h2_schema), str(h2_input), str(workload), str(output), str(repetitions), mode]
            invocation = process(command, target, args.timeout)
            invocation["disk_files"] = disk_files(target)
            phases[phase] = invocation
            if shared:
                invocation["rss_scope"] = "whole group, including one validated preload and all listed cases; not per-case RSS"
            else:
                results[0][phase] = invocation
            if invocation["returncode"] != 0:
                raise ValueError(f"{phase} child failed ({invocation['returncode']}); see {target.relative_to(args.output)}/stderr.log and raw.jsonl")
            records = read_records(output, cases, backend, mode, repetitions, expected)
            for result in results:
                if shared:
                    result[phase] = {}
                result[phase]["driver"] = records[result["name"]]
            if not args.retain_databases:
                for item in invocation["disk_files"]:
                    (target / item["path"]).unlink()
        for result in results:
            complete_result(result)
    except (OSError, ValueError, KeyError, TypeError, json.JSONDecodeError) as error:
        for result in results:
            result["error"] = str(error)
    evidence = directory / "evidence.json"
    if shared:
        for result in results:
            result["cache_state"]["engine"] = "warm after validation and any earlier cases in this group; no engine-cold measurement"
            result["process_scope"] = {"kind": "shared-read-only-memory-preload",
                                       "evidence": str(evidence.relative_to(args.output))}
    save_json(evidence, {"cases": results, "phases": phases} if shared else results[0])
    return results



def system_metadata(output):
    stat = os.statvfs(output)
    mountinfo = Path("/proc/self/mountinfo").read_text(encoding="utf-8")
    return {"os": platform.platform(), "uname": list(os.uname()), "python": sys.version, "python_executable": identity(sys.executable),
            "cpu": Path("/proc/cpuinfo").read_text(encoding="utf-8"), "mountinfo": mountinfo,
            "filesystem": {"device": output.stat().st_dev, "block_size": stat.f_bsize, "fragment_size": stat.f_frsize, "flags": stat.f_flag},
            "affinity": sorted(os.sched_getaffinity(0)), "exclusive": "one benchmark child at a time under output lock; unrelated OS processes not excluded; no pinned-runner qualification",
            "environment": {name: os.environ[name] for name in ("LD_PRELOAD", "LD_LIBRARY_PATH", "MALLOC_ARENA_MAX", "OMP_NUM_THREADS", "JAVA_TOOL_OPTIONS", "JDK_JAVA_OPTIONS", "_JAVA_OPTIONS", "TZ", "LANG", "LC_ALL") if name in os.environ}}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output", type=repo_path, required=True)
    parser.add_argument("--driver", type=repo_path, required=True)
    parser.add_argument("--build-metadata", type=repo_path, required=True)
    parser.add_argument("--dataset", type=repo_path, action="append", default=[])
    parser.add_argument("--rows", type=int, default=1000000)
    parser.add_argument("--seed", type=int, default=20261114)
    parser.add_argument("--holdout-seed", type=int)
    parser.add_argument("--repetitions", type=int, default=20)
    parser.add_argument("--backends", nargs="+", choices=("goose", "sqlite", "duckdb", "h2"), default=["goose", "sqlite", "duckdb", "h2"])
    parser.add_argument("--modes", nargs="+", choices=("memory", "native"), default=["memory", "native"])
    parser.add_argument("--case", action="append", default=[], help="explicit glob selection; evidence discloses a partial matrix")
    parser.add_argument("--peer-tools", type=repo_path, default=ROOT / "build/tools/benchmark-peers")
    parser.add_argument("--java", type=repo_path)
    parser.add_argument("--timeout", type=float, default=600, help="seconds per benchmark child and per independent SQLite oracle")
    parser.add_argument("--retain-databases", action="store_true")
    args = parser.parse_args()
    if platform.system() != "Linux":
        parser.error("current evidence sampler uses Linux wait4 RSS and /proc; no unlabelled platform fallback")
    if args.repetitions < 1 or not math.isfinite(args.timeout) or args.timeout <= 0 or args.rows < 100 or not 0 <= args.seed < 2**64:
        parser.error("positive repetitions/finite timeout, rows>=100, unsigned 64-bit seed required")
    if args.holdout_seed is not None and (not 0 <= args.holdout_seed < 2**64 or args.holdout_seed == args.seed):
        parser.error("holdout must be a distinct unsigned 64-bit seed")
    args.output.mkdir()
    lock = args.output / "exclusive.lock"
    with lock.open("x") as stream:
        stream.write(str(os.getpid()) + "\n")
    evidence = {"version": 1, "status": "FAIL", "arguments": {name: str(value) if isinstance(value, Path) else [str(item) for item in value] if isinstance(value, list) else value for name, value in vars(args).items()}, "system": system_metadata(args.output),
                "method": "independent typed dataset verify + SQLite oracle, then child preflight before published timing; setup/teardown/hash untimed; raw evidence retained on failures; no throughput promises", "datasets": [], "results": [],
                "comparison_scope": {"goose_sqlite": "shared C driver; SQLite exclusive lock/FULL sync/DELETE journal on disk, memory separately non-durable", "duckdb": "scans/joins/aggregation only, separately labelled Python wrapper-inclusive", "h2": "embedded relational SQL, separately labelled JDBC/JVM inclusive", "native": "Goose qualification prerequisite enforced by actual public library; unqualified is failure"}}
    try:
        build = json.loads(args.build_metadata.read_text(encoding="utf-8"))
        if build.get("returncode") != 0 or not all(name in build for name in ("commands", "cflags", "compiler", "engine", "goose")):
            raise ValueError("missing actual successful build provenance")
        for name in ("compiler", "engine", "goose"):
            if identity(build[name]["path"])["sha256"] != build[name]["sha256"]:
                raise ValueError(f"build identity changed: {name}")
        evidence["build"] = {"record": build, "identity": identity(args.build_metadata), "driver": identity(args.driver)}
        if "artifact" not in build or build["artifact"]["sha256"] != identity(args.driver)["sha256"]:
            raise ValueError("driver executable does not match its actual build artifact identity")
        sdk_build = build.get("sdk_build", {}).get("record")
        if sdk_build is not None and (sdk_build.get("returncode") != 0 or sdk_build.get("engine", {}).get("sha256") != build["engine"]["sha256"]):
            raise ValueError("SDK build record does not identify the linked engine archive")
        for dependency in build.get("dynamic_dependencies", {}).get("contents", []):
            if identity(dependency["path"])["sha256"] != dependency["sha256"]:
                raise ValueError(f"linked dependency changed: {dependency['path']}")
        evidence["oracle_runtime"] = {"sqlite_version": sqlite3.sqlite_version, "python_sqlite_module": identity(sqlite3.__file__), "storage_adaptation": "exact integer cents and epoch days; no SQLite decimal/date type-rule proof"}
        evidence["sources"] = {str(path.relative_to(ROOT)): identity(path) for path in sorted((ROOT / "bench").glob("*")) if path.is_file()}
        evidence["registry"] = identity(ROOT / "src/contract.registry")
        evidence["peer_pins"] = peers.pins()
        if args.java:
            evidence["java"] = identity(args.java)
            release = args.java.parent.parent / "release"
            evidence["java_release"] = {"identity": identity(release), "content": release.read_text(encoding="utf-8")}
            java_pin = peers.pins()["java"]
            if args.java.parent.parent != ROOT / java_pin["home"]:
                raise ValueError("Java tool is not the pinned repository JDK home")
            archive = ROOT / java_pin["archive"]
            evidence["java_archive"] = identity(archive)
            if evidence["java_archive"]["sha256"] != java_pin["sha256"]:
                raise ValueError("pinned JDK archive content mismatch")
            evidence["java_runtime_contents"] = {str(path.relative_to(args.java.parent.parent)): identity(path) for path in sorted((args.java.parent.parent / "lib").rglob("*")) if path.is_file()}
        sources = [(source, "tuning") for source in args.dataset]
        if not sources:
            for distribution_name in ("uniform", "zipf-like"):
                source = args.output / f"dataset-{distribution_name}-{args.seed}"
                dataset.generate(source, args.rows, args.seed, distribution_name)
                sources.append((source, "tuning"))
        if args.holdout_seed is not None:
            for distribution_name in ("uniform", "zipf-like"):
                source = args.output / f"holdout-{distribution_name}-{args.holdout_seed}"
                dataset.generate(source, args.rows, args.holdout_seed, distribution_name)
                sources.append((source, "holdout"))
        rng = random.Random(args.seed)
        for dataset_index, (source, role) in enumerate(sources):
            manifest = dataset.verify(source)
            if role == "tuning" and manifest["seed"] == args.holdout_seed:
                raise ValueError("holdout seed is already used by a tuning dataset")
            workload_seed = args.holdout_seed if role == "holdout" else args.seed
            cases = corpus(manifest, workload_seed)
            selected = [case for case in cases if not args.case or any(fnmatch.fnmatchcase(case.name, pattern) for pattern in args.case)]
            if not selected:
                raise ValueError("case selection matched nothing")
            target = args.output / f"matrix-{dataset_index}-{manifest['distribution']}-{role}"
            target.mkdir()
            save_json(target / "corpus.json", {"seed": workload_seed, "cases": [case.record() for case in cases], "selected": [case.name for case in selected]})
            jobs, excluded = benchmark_pairs(selected, args.backends, args.modes)
            save_json(target / "not-applicable.json", excluded)
            evidence.setdefault("not_applicable", []).extend({**item, "dataset_index": dataset_index} for item in excluded)
            if not jobs:
                raise ValueError("case/backend/mode selection has no applicable workloads")
            applicable = {case.name for case, _, _ in jobs}
            baseline = target / "sqlite-preload.db"
            sqlite_options = preload_sqlite(source, manifest, baseline)
            h2_input = target / "h2-input.bin"
            h2_schema = target / "h2-schema.sql"
            if any(backend == "h2" for _, backend, _ in jobs):
                peers.write_h2_input(source, manifest, h2_input)
                with h2_schema.open("x", encoding="utf-8") as stream:
                    stream.write(peers.peer_schema(source))
            oracles = {}
            oracle_errors = {}
            with closing(sqlite3.connect(f"{baseline.as_uri()}?mode=ro", uri=True, isolation_level=None)) as source_connection:
                for case in selected:
                    if case.name not in applicable:
                        continue
                    if case.expected_error:
                        oracles[case.name] = None
                        continue
                    adapted = expected_case(case)
                    try:
                        if read_only_case(adapted):
                            oracles[case.name] = bounded_oracle(source_connection, adapted, args.timeout)
                        else:
                            # Failed fixture or measured DML must not affect a
                            # later case, even when setup or teardown fails.
                            with closing(sqlite3.connect(":memory:", isolation_level=None)) as connection:
                                source_connection.backup(connection)
                                configure_sqlite(connection, memory=True)
                                oracles[case.name] = bounded_oracle(connection, adapted, args.timeout)
                    except (ValueError, TypeError, OverflowError, sqlite3.Error) as error:
                        oracles[case.name] = None
                        oracle_errors[case.name] = str(error)
            save_json(target / "oracles.json", oracles)
            save_json(target / "oracle-errors.json", oracle_errors)
            evidence["datasets"].append({"path": str(source), "role": role, "manifest": manifest, "manifest_identity": identity(source / "manifest.json"), "corpus_identity": identity(target / "corpus.json"), "sqlite_preload_options": sqlite_options, "sqlite_adaptation": "DECIMAL stored as exact cents INTEGER; DATE as epoch-day INTEGER; INCLUDE columns appended to secondary index keys; no SQLite measurement for exact type semantics", "full_corpus_cases": len(cases), "selected_cases": len(selected), "scale_qualified": manifest["rows"] == 1000000})
            rng.shuffle(jobs)
            scheduled = batches(jobs, oracles)
            save_json(target / "run-order.json", [{"cases": [case.name for case in group], "backend": backend,
                                                   "mode": mode} for group, backend, mode in scheduled])
            for index, (group, backend, mode) in enumerate(scheduled):
                directory = target / f"case-{index:04d}-{backend}-{mode}"
                results = run_cases(args, group, backend, mode, directory, source, baseline, h2_input, h2_schema, oracles)
                with (args.output / "results.jsonl").open("a", encoding="utf-8") as stream:
                    for result in results:
                        result.update({"dataset_index": dataset_index, "dataset_role": role, "dataset_seed": manifest["seed"],
                                       "workload_seed": workload_seed, "distribution_name": manifest["distribution"]})
                        evidence["results"].append(result)
                        stream.write(json.dumps(result, sort_keys=True) + "\n")
        evidence["status"] = "PASS" if evidence["results"] and all(result["status"] == "PASS" for result in evidence["results"]) else "FAIL"
    except (OSError, ValueError, KeyError, TypeError, sqlite3.Error) as error:
        evidence["fatal_error"] = str(error)
    finally:
        holdout = [result for result in evidence["results"] if result["dataset_role"] == "holdout"]
        evidence["summary"] = {
            "passed": sum(result["status"] == "PASS" for result in evidence["results"]),
            "failed": sum(result["status"] != "PASS" for result in evidence["results"]),
            "not_applicable": len(evidence.get("not_applicable", [])),
            "partial_matrix": bool(args.case or args.dataset or args.rows != 1000000 or args.repetitions < 20
                                   or args.holdout_seed is None
                                   or set(args.backends) != {"goose", "sqlite", "duckdb", "h2"}
                                   or set(args.modes) != {"memory", "native"}),
            "holdout_validated": bool(holdout) and "fatal_error" not in evidence and all(result["status"] == "PASS" for result in holdout),
        }
        save_json(args.output / "evidence.json", evidence)
    print(json.dumps({"status": evidence["status"], "output": str(args.output), **evidence["summary"]}))
    return 0 if evidence["status"] == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main())
