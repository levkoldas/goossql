#!/usr/bin/env python3
"""Observe the actual Linux transfer loop; this is not native SQL qualification."""
import argparse
import errno
import os
from pathlib import Path
import subprocess

from campaign import WRITES, read_trace, require, save_json


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("interposer", "runner", "output"):
        parser.add_argument(f"--{name}", type=Path, required=True)
    args = parser.parse_args()
    output = args.output.resolve()
    output.mkdir(mode=0o700)
    root = output / "root"
    root.mkdir()
    trace_path = output / "trace.jsonl"
    command = [str(args.runner.resolve(strict=True)), str(root)]
    env = {key: value for key, value in os.environ.items()
           if not key.startswith("GS_BOUNDARY_") and key != "LD_PRELOAD"}
    env.update(LD_PRELOAD=str(args.interposer.resolve(strict=True)),
               GS_BOUNDARY_ROOT=str(root), GS_BOUNDARY_SHORT_WRITE="1")
    evidence = {"command": command, "short_write_event": 1, "status": "running",
                "native_sql_qualified": False, "physical_power_loss_qualified": False}
    evidence_path = output / "evidence.json"
    save_json(evidence_path, evidence)
    try:
        with trace_path.open("xb") as trace, (output / "stdout.log").open("xb") as stdout, (output / "stderr.log").open("xb") as stderr:
            env["GS_BOUNDARY_FD"] = str(trace.fileno())
            result = subprocess.run(command, env=env, pass_fds=(trace.fileno(),),
                                    stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr, timeout=10)
        evidence["returncode"] = result.returncode
        require(result.returncode == 0, f"native transfer fixture failed: {output}")
        events = read_trace(trace_path, 32768)
        writes = [e for e in events[1::2] if e["operation"] in WRITES]
        require([(e["event"], e["offset"], e["length"], e["result"], e["errno"]) for e in writes] ==
                [(1, 4096, 12, 6, 0), (2, 4102, 6, -1, errno.ENOSPC)], "write prefix or suffix mismatch")
        require(writes[0]["fd"] == writes[1]["fd"] and not any(root.iterdir()), "target or cleanup mismatch")
        evidence.update(status="passed", completed_writes=writes)
    except Exception as error:
        evidence.update(status="failed", error=str(error))
        raise
    finally:
        save_json(evidence_path, evidence)
    print(f"native positioned short write and ENOSPC: exact 6-byte prefix: {output}")


if __name__ == "__main__":
    main()
