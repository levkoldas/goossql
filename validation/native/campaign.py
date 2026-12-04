#!/usr/bin/env python3
"""Linux process-interruption evidence, never power-loss/native qualification.

Method: vary one before/after operation boundary, reopen, and check invariants
(https://www.sqlite.org/atomiccommit.html#_testing_atomic_commit_behavior).
Unlike SQLite's simulated-power-loss VFS, this tool only exits a real process;
it does not discard/reorder kernel writes or emulate hardware failure.
Sync failure contract: https://man7.org/linux/man-pages/man2/fsync.2.html
Descriptor inheritance: https://docs.python.org/3/library/subprocess.html

Build with make -f validation/native/native.mk native-interrupt-tools first.
Create the output parent directory, then run from the repo root:
  python3 validation/native/campaign.py --mode probe \
      --interposer build/validation/native/interrupt.so \
      --probe build/validation/native/native-probe --output build/evidence/probe-evidence
  python3 validation/native/campaign.py --mode sql \
      --interposer build/validation/native/interrupt.so \
      --inventory examples/inventory/inventory --output build/evidence/sql-evidence
Output directories must not exist. SQL mode deliberately fails if inventory
rejects qualified_durable=0. Probe mode checks only old/new primitive publication;
it does not run SQL, exercise journal recovery, or replay an operation UUID.

Each mutation cut also gets a complete before/after sweep of its first reopen's
observed operations; recovery cuts then reopen without further fault injection.
SQL cases reconcile, replay the same UUID, reconcile, replay it again and reconcile.
Sync-EIO cases run in new processes and must collectively observe COMMIT_UNKNOWN
(exit 17) in SQL mode. No same-connection retry or qualification override occurs.
evidence.json summarizes scope/status; cases.jsonl indexes case.json files with
exact commands, boundary environments, returns, bounded logs and event traces.
"""

import argparse
from contextlib import contextmanager
import errno
import hashlib
import json
import math
import os
from pathlib import Path
import selectors
import shutil
import signal
import stat
import subprocess
import sys
import time


VERSION = 1
UUID = "4d5aa000-0000-4000-8000-000000000001"
OPERATIONS = {"pread", "pread64", "pwrite", "pwrite64", "fsync", "fdatasync",
              "ftruncate", "ftruncate64", "renameat", "renameat2", "unlinkat", "close"}
TRACE_KEYS = {"event", "edge", "operation", "fd", "offset", "length", "result", "errno"}
PREFIX_KEYS = ("event", "edge", "operation", "offset", "length", "result", "errno")


class CampaignError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise CampaignError(message)


def save_json(path, document):
    with path.open("w", encoding="utf-8") as stream:
        json.dump(document, stream, indent=2, sort_keys=True)
        stream.write("\n")


def read_trace(path, limit, *, cut=None):
    require(path.stat().st_size <= limit, f"trace exceeds byte limit: {path}")
    events = []
    with path.open("r", encoding="utf-8") as stream:
        for line_number, line in enumerate(stream, 1):
            require(line.endswith("\n"), f"incomplete trace record: {path}:{line_number}")
            try:
                item = json.loads(line)
            except json.JSONDecodeError as error:
                raise CampaignError(f"invalid trace JSON: {path}:{line_number}: {error}") from error
            require(isinstance(item, dict) and set(item) == TRACE_KEYS,
                    f"invalid trace schema: {path}:{line_number}")
            for key in ("event", "fd", "offset", "length"):
                require(type(item[key]) is int, f"noninteger {key}: {path}:{line_number}")
            expected_event = line_number // 2 + line_number % 2
            expected_edge = "before" if line_number % 2 else "after"
            require(item["event"] == expected_event and item["edge"] == expected_edge,
                    f"unpaired or noncontiguous trace: {path}:{line_number}")
            require(item["operation"] in OPERATIONS and item["fd"] >= 0 and item["length"] >= 0,
                    f"invalid operation/descriptor/length: {path}:{line_number}")
            if expected_edge == "before":
                require(item["result"] is None and item["errno"] is None,
                        f"before record has a result: {path}:{line_number}")
            else:
                require(type(item["result"]) is int and type(item["errno"]) is int,
                        f"after record lacks result: {path}:{line_number}")
                previous = events[-1]
                require(all(item[key] == previous[key] for key in
                            ("event", "operation", "fd", "offset", "length")),
                        f"event pair disagrees: {path}:{line_number}")
                require(item["errno"] >= 0 and (item["result"] < 0 or item["errno"] == 0),
                        f"invalid result/errno: {path}:{line_number}")
            events.append(item)
    require(events, f"missing target trace: {path}")
    if cut is None:
        require(events[-1]["edge"] == "after", f"incomplete operation: {path}")
    else:
        number, edge = cut
        expected_count = number * 2 - (edge == "before")
        require(len(events) == expected_count and events[-1]["event"] == number
                and events[-1]["edge"] == edge, f"cut missing or extra events: {path}")
    return events


def compare_prefix(actual, baseline, *, injection=False):
    require(len(actual) <= len(baseline), "trace prefix exceeds baseline")
    for index, item in enumerate(actual):
        keys = PREFIX_KEYS
        if injection and index == len(actual) - 1:
            keys = tuple(key for key in PREFIX_KEYS if key not in ("result", "errno"))
        require(all(item[key] == baseline[index][key] for key in keys),
                f"trace prefix divergence at record {index + 1}: {item} != {baseline[index]}")


def copy_namespace(source, destination):
    # Whole namespace, including persistent locks/journals/hidden artifacts.
    # Reject links/special files rather than copying an escape out of the case.
    for directory, directories, files in os.walk(source, followlinks=False):
        for name in directories + files:
            entry = Path(directory) / name
            mode = entry.lstat().st_mode
            require(stat.S_ISDIR(mode) or stat.S_ISREG(mode), f"nonordinary namespace entry: {entry}")
    shutil.copytree(source, destination)


def namespace_digest(root):
    result = {}
    for directory, directories, files in os.walk(root, followlinks=False):
        directories.sort()
        for name in sorted(files):
            path = Path(directory) / name
            require(stat.S_ISREG(path.lstat().st_mode), f"nonregular seed artifact: {path}")
            digest = hashlib.sha256()
            with path.open("rb") as stream:
                for block in iter(lambda: stream.read(65536), b""):
                    digest.update(block)
            result[str(path.relative_to(root))] = {"bytes": path.stat().st_size,
                                                  "sha256": digest.hexdigest()}
    require(result, "seed namespace is empty")
    return result


class Campaign:
    def __init__(self, args):
        self.args = args
        self.output = args.output
        self.output.mkdir(mode=0o700)  # Exclusive: never reuse/delete user data.
        (self.output / "cases").mkdir()
        self.index = (self.output / "cases.jsonl").open("x", encoding="utf-8")
        self.document = {
            "evidence_version": VERSION, "status": "running", "mode": args.mode,
            "scope": ("real Linux process interruption and reported post-success sync EIO; "
                      "SQL UUID/integrity reconciliation" if args.mode == "sql" else
                      "real Linux primitive/interposer verification only; not SQL recovery qualification"),
            "power_loss_qualified": False, "native_qualification_changed": False,
            "sql_qualified": False, "case_index": "cases.jsonl", "cases": 0,
            "commands": {"interposer": str(args.interposer),
                         "inventory": str(args.inventory) if args.inventory else None,
                         "probe": str(args.probe) if args.probe else None},
            "limits": {"timeout_seconds": args.timeout, "log_bytes_per_stream": args.log_limit,
                       "trace_bytes_per_command": args.trace_limit},
            "cut_scope": "all baseline mutation operations, then all first-reopen operations for every mutation cut",
            "recovery_cut_depth": 1,
            "operation_agreement": list(PREFIX_KEYS),
            "descriptor_comparison": "fds are validated within pairs but excluded between independent processes",
            "operation_uuid": UUID if args.mode == "sql" else None,
            "sync_eio_cases": 0, "commit_unknown_cases": 0,
        }
        save_json(self.output / "evidence.json", self.document)

    @contextmanager
    def case(self, name, *, source=None, **metadata):
        directory = self.output / "cases" / name
        directory.mkdir()
        root = directory / "root"
        if source is None:
            root.mkdir()
        else:
            copy_namespace(source, root)
        case = {"evidence_version": VERSION, "name": name, "status": "running",
                "source": str(source) if source else None, "runs": [], **metadata}
        save_json(directory / "case.json", case)
        try:
            yield directory, root, case
        except BaseException as error:
            case["status"] = "failed"
            case["error"] = f"{type(error).__name__}: {error}"
            raise
        else:
            case["status"] = "passed"
        finally:
            save_json(directory / "case.json", case)
            self.index.write(json.dumps({"name": name, "status": case["status"],
                                        "evidence": str((directory / "case.json").relative_to(self.output))}) + "\n")
            self.index.flush()
            self.document["cases"] += 1

    def command(self, action, root):
        if self.args.mode == "probe":
            return [str(self.args.probe), {"create": "init", "place": "mutate", "reconcile": "verify"}[action], str(root)]
        command = [str(self.args.inventory), action, str(root / "inventory.gs")]
        if action == "place":
            command.extend([UUID, "1", "1", "2"])
        return command

    def run(self, case_state, action, label, *, cut=None, fail_sync=None, allow=(0,), traced=True):
        directory, root, case = case_state
        command = self.command(action, root)
        trace_path = directory / f"{label}.events.jsonl"
        stdout_path = directory / f"{label}.stdout"
        stderr_path = directory / f"{label}.stderr"
        record = {"label": label, "command": command, "returncode": None,
                  "trace": trace_path.name if traced else None,
                  "stdout": stdout_path.name, "stderr": stderr_path.name,
                  "cut": {"event": cut[0], "edge": cut[1]} if cut else None,
                  "fail_sync": fail_sync}
        case["runs"].append(record)
        save_json(directory / "case.json", case)
        env = {key: value for key, value in os.environ.items()
               if not key.startswith("GS_BOUNDARY_") and key != "LD_PRELOAD"}
        trace = trace_path.open("xb") if traced else None
        if traced:
            env.update(LD_PRELOAD=str(self.args.interposer), GS_BOUNDARY_FD=str(trace.fileno()),
                       GS_BOUNDARY_ROOT=str(root))
            if cut:
                env.update(GS_BOUNDARY_CUT=str(cut[0]), GS_BOUNDARY_EDGE=cut[1])
            if fail_sync is not None:
                env["GS_BOUNDARY_FAIL_SYNC"] = str(fail_sync)
        record["boundary_environment"] = {key: value for key, value in env.items()
                                           if key.startswith("GS_BOUNDARY_") or key == "LD_PRELOAD"}
        started = time.monotonic()
        failure = None
        try:
            with stdout_path.open("xb") as out, stderr_path.open("xb") as err:
                with subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                      stderr=subprocess.PIPE, env=env, pass_fds=(trace.fileno(),) if trace else (),
                                      start_new_session=True) as process:
                    sizes = {"stdout": 0, "stderr": 0}
                    def terminate_group():
                        try:
                            os.killpg(process.pid, signal.SIGKILL)
                        except ProcessLookupError:
                            # The group already exited between observation and kill.
                            return

                    terminated = False
                    with selectors.DefaultSelector() as selector:
                        for pipe, name, target in ((process.stdout, "stdout", out), (process.stderr, "stderr", err)):
                            os.set_blocking(pipe.fileno(), False)
                            selector.register(pipe, selectors.EVENT_READ, (name, target))
                        try:
                            while selector.get_map() or process.poll() is None:
                                if failure is None and time.monotonic() - started > self.args.timeout:
                                    failure = "subprocess timeout"
                                if failure is None and trace and trace_path.stat().st_size > self.args.trace_limit:
                                    failure = "trace byte limit exceeded"
                                if failure is not None and not terminated:
                                    terminate_group()
                                    terminated = True
                                for key, _ in selector.select(0.05):
                                    data = os.read(key.fileobj.fileno(), 65536)
                                    if not data:
                                        selector.unregister(key.fileobj)
                                        continue
                                    name, target = key.data
                                    remaining = max(0, self.args.log_limit - sizes[name])
                                    target.write(data[:remaining])
                                    sizes[name] += len(data)
                                    if sizes[name] > self.args.log_limit and failure is None:
                                        failure = f"{name} byte limit exceeded"
                            record["returncode"] = process.wait()
                        except BaseException:
                            if not terminated:
                                terminate_group()
                            process.wait()
                            raise
                        finally:
                            process.stdout.close()
                            process.stderr.close()
                    record["output_bytes"] = sizes
        finally:
            if trace:
                trace.close()
            record["duration_seconds"] = time.monotonic() - started
            if failure:
                record["error"] = failure
            save_json(directory / "case.json", case)
        require(failure is None, f"{directory.name}/{label}: {failure}")
        require(record["returncode"] != 87, f"{directory.name}/{label}: interposer instrumentation error")
        require(record["returncode"] in allow,
                f"{directory.name}/{label}: exit {record['returncode']}, expected {allow}; see {stderr_path}")
        if not traced:
            return [], record
        events = read_trace(trace_path, self.args.trace_limit, cut=cut)
        record["observed_events"] = events[-1]["event"]
        if self.args.mode == "probe" and action == "reconcile" and not cut:
            require(stdout_path.read_bytes() in (b"old\n", b"new\n"), "probe verify did not report exactly old/new")
        return events, record

    def finish(self, state, *, reopened=False):
        if not reopened:
            self.run(state, "reconcile", "reopen-reconcile")
        if self.args.mode == "sql":
            self.run(state, "place", "uuid-replay")
            self.run(state, "reconcile", "post-replay-reconcile")
            self.run(state, "place", "uuid-idempotency-replay")
            self.run(state, "reconcile", "final-reconcile")

    def recovery_matrix(self, parent_name, interrupted_root):
        with self.case(f"{parent_name}-recovery-baseline", source=interrupted_root,
                       kind="recovery-baseline", parent=parent_name) as state:
            baseline, _ = self.run(state, "reconcile", "recovery-baseline")
            self.finish(state, reopened=True)
        for event in baseline[::2]:
            number = event["event"]
            for edge in ("before", "after"):
                name = f"{parent_name}-recovery-{number:06d}-{edge}"
                with self.case(name, source=interrupted_root, kind="recovery-cut",
                               parent=parent_name, event=number, edge=edge) as state:
                    actual, _ = self.run(state, "reconcile", "recovery-cut", cut=(number, edge), allow=(86,))
                    compare_prefix(actual, baseline)
                    self.finish(state)

    def execute(self):
        with self.case("seed", kind="seed") as state:
            # No preload is intentional: a SQL qualification rejection must remain
            # the inventory process's hard failure, not an empty-trace green skip.
            self.run(state, "create", "create", traced=False)
            seed = state[1]
            self.document["seed_namespace"] = namespace_digest(seed)
        with self.case("baseline", source=seed, kind="mutation-baseline") as state:
            baseline, _ = self.run(state, "place", "mutation-baseline")
            if self.args.mode == "probe":
                self.run(state, "reconcile", "verify-published")
                require((state[0] / "verify-published.stdout").read_bytes() == b"new\n",
                        "baseline probe mutation did not publish new state")
            else:
                self.finish(state)
        self.document["baseline_events"] = baseline[-1]["event"]
        for event in baseline[::2]:
            number = event["event"]
            for edge in ("before", "after"):
                name = f"mutation-{number:06d}-{edge}"
                with self.case(name, source=seed, kind="mutation-cut", event=number, edge=edge) as state:
                    actual, _ = self.run(state, "place", "mutation-cut", cut=(number, edge), allow=(86,))
                    compare_prefix(actual, baseline)
                    # Clone the entire interrupted namespace before any reopen
                    # changes it. Nested cuts exercise recovery, not a clean seed.
                    self.recovery_matrix(name, state[1])
                    self.finish(state)
        sync_events = [event for event in baseline if event["edge"] == "after"
                       and event["operation"] in ("fsync", "fdatasync") and event["result"] == 0]
        require(sync_events, "no successful target sync observed; sync-EIO sweep cannot run")
        for event in sync_events:
            number = event["event"]
            with self.case(f"sync-eio-{number:06d}", source=seed, kind="post-success-sync-eio",
                           event=number) as state:
                allowed = (0, 1, 17) if self.args.mode == "sql" else (1,)
                actual, record = self.run(state, "place", "sync-eio", fail_sync=number, allow=allowed)
                prefix_length = number * 2
                require(len(actual) >= prefix_length, "sync EIO event never reached")
                prefix = actual[:prefix_length]
                compare_prefix(prefix, baseline[:prefix_length], injection=True)
                require(prefix[-1]["operation"] in ("fsync", "fdatasync")
                        and prefix[-1]["result"] == -1 and prefix[-1]["errno"] == errno.EIO,
                        "requested post-success sync EIO was not recorded")
                self.document["sync_eio_cases"] += 1
                if record["returncode"] == 17:
                    self.document["commit_unknown_cases"] += 1
                self.finish(state)
        if self.args.mode == "sql":
            require(self.document["commit_unknown_cases"] > 0,
                    "sync-EIO sweep produced no COMMIT_UNKNOWN exit 17; SQL uncertain-completion contract not exercised")
        self.document["status"] = "passed"

    def close(self):
        self.index.close()
        save_json(self.output / "evidence.json", self.document)


def existing_file(text):
    path = Path(text).resolve(strict=True)
    if not path.is_file():
        raise argparse.ArgumentTypeError(f"not a regular file: {path}")
    return path


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--mode", choices=("sql", "probe"), required=True)
    parser.add_argument("--interposer", type=existing_file, required=True)
    parser.add_argument("--probe", type=existing_file)
    parser.add_argument("--inventory", type=existing_file)
    parser.add_argument("--output", type=Path, required=True, help="new directory; its parent must exist")
    parser.add_argument("--timeout", type=float, default=30.0, help="seconds per subprocess")
    parser.add_argument("--log-limit", type=int, default=65536, help="maximum bytes per stdout/stderr stream")
    parser.add_argument("--trace-limit", type=int, default=64 * 1024 * 1024, help="maximum trace bytes per command")
    args = parser.parse_args()
    if not sys.platform.startswith("linux"):
        parser.error("real boundary campaigns require Linux /proc and LD_PRELOAD")
    binary = args.inventory if args.mode == "sql" else args.probe
    if binary is None:
        parser.error(f"--{'inventory' if args.mode == 'sql' else 'probe'} is required in {args.mode} mode")
    if not os.access(binary, os.X_OK):
        parser.error(f"not executable: {binary}")
    if not math.isfinite(args.timeout) or args.timeout <= 0 or args.log_limit <= 0 or args.trace_limit <= 0:
        parser.error("timeout and byte limits must be finite and positive")
    args.output = args.output.resolve()
    campaign = None
    try:
        campaign = Campaign(args)
        try:
            campaign.execute()
        except BaseException as error:
            campaign.document["status"] = "failed"
            campaign.document["error"] = f"{type(error).__name__}: {error}"
            raise
        finally:
            campaign.close()
    except (CampaignError, OSError) as error:
        print(f"campaign failed: {error}", file=sys.stderr)
        return 1
    print(f"{args.mode} process-interruption evidence: {args.output / 'evidence.json'}")
    print("power_loss_qualified=false; no native qualification changed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
