#!/usr/bin/env python3
"""Native conformance suite driver including T39 RETURNING marker-sync EIO."""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "validation/native"))
from campaign import commit_boundary, read_trace


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: native_conformance.py BINARY INTERPOSER")
    binary = Path(sys.argv[1]).resolve(strict=True)
    interposer = Path(sys.argv[2]).resolve(strict=True)
    tmp_root = ROOT / "build/tools/tmp"
    tmp_root.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="goossql-native-conf-", dir=tmp_root) as raw:
        work = Path(raw)
        # Run T24, F11, T32-T34, T38, T50, T52, I14, I16, tmpfs refusal.
        subprocess.run([str(binary), str(work)], check=True, timeout=120)

        # T39: Native RETURNING + marker-sync EIO -> COMMIT_UNKNOWN (17), 0 rows exposed, reopen recovers new state.
        seed_dir = work / "t39-seed"
        seed_dir.mkdir()
        seed_db = seed_dir / "t39.gs"
        subprocess.run([str(binary), "t39-init", str(seed_db)], check=True, timeout=30)

        base_dir = work / "t39-base"
        shutil.copytree(seed_dir, base_dir)
        trace_path = work / "t39-base.jsonl"
        with trace_path.open("wb") as trace_fd:
            env = dict(os.environ, LD_PRELOAD=str(interposer),
                       GS_BOUNDARY_ROOT=str(base_dir), GS_BOUNDARY_FD=str(trace_fd.fileno()))
            subprocess.run([str(binary), "t39-mutate", str(base_dir / "t39.gs")],
                           env=env, pass_fds=(trace_fd.fileno(),), check=True, timeout=30)
        events = read_trace(trace_path, 16 * 1024 * 1024)
        marker_write, marker_sync = commit_boundary(events)

        fault_dir = work / "t39-fault"
        shutil.copytree(seed_dir, fault_dir)
        fault_trace = work / "t39-fault.jsonl"
        with fault_trace.open("wb") as trace_fd:
            env = dict(os.environ, LD_PRELOAD=str(interposer),
                       GS_BOUNDARY_ROOT=str(fault_dir), GS_BOUNDARY_FD=str(trace_fd.fileno()),
                       GS_BOUNDARY_FAIL_SYNC=str(marker_sync))
            res = subprocess.run([str(binary), "t39-mutate", str(fault_dir / "t39.gs")],
                                 env=env, pass_fds=(trace_fd.fileno(),), timeout=30)
        assert res.returncode == 17, f"expected COMMIT_UNKNOWN exit 17, got {res.returncode}"
        subprocess.run([str(binary), "t39-verify", str(fault_dir / "t39.gs")], check=True, timeout=30)
        print(f"T39 native RETURNING marker-sync EIO (event {marker_sync}) returned COMMIT_UNKNOWN with 0 rows exposed and recovered committed rows")


if __name__ == "__main__":
    main()
