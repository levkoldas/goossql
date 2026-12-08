#!/usr/bin/env python3
"""Actual KVM guest power cuts on a bounded volatile NBD device.

Research/algorithm contracts:
 https://github.com/NetworkBlockDevice/nbd/blob/master/doc/proto.md
 https://www.qemu.org/docs/master/system/invocation.html
 https://www.kernel.org/doc/Documentation/block/writeback_cache_control.txt
 https://www.sqlite.org/atomiccommit.html#_testing_atomic_commit_behavior
 https://man7.org/linux/man-pages/man8/mke2fs.8.html

The existing interrupt.so selects a before/after application syscall boundary.
The guest-only preload gate holds _exit(86) in SIGSTOP instead of exiting. On its
bounded serial marker the host FIRST freezes NBD request processing (an already
in-flight flush can complete and is timestamped), then SIGKILLs QEMU. Unflushed
sector overlay is discarded, not written to the backing image. Reboot mounts
ext4 normally, including its real kernel journal recovery, and executes the
actual verify argv. No target-side sync/unmount can occur after a selected cut.

Default full matrix: all baseline mutation syscall edges, then all first-reopen
verify syscall edges per mutation cut, followed by uninterrupted final verify.
Mount-time ext4 replay itself is not instrumented by the application interposer.
--smoke runs the baseline and one real mutation powercut/reopen (not full matrix).
Native probe verifies the exact eight-byte old/new state. Inventory mode checks
the ordered typed SQL report before and after idempotent UUID replay. Custom
argv mode checks its supplied program's return/output. No mode qualifies real
devices or enables the SDK's durability flags.
All images/evidence are new owned repository output; no host mounts/raw devices,
root/sudo, destructive host actions, or input cleanup are used.

Example:
 python3 validation/native/powercut.py --guest build/tools/native-vm-image \
   --output build/evidence/native-vm-smoke --smoke
"""

import argparse
import json
import os
from pathlib import Path
import selectors
import shutil
import signal
import socket
import subprocess
import sys
import time

from campaign import CampaignError, WRITES, commit_boundary, compare_prefix, crash_images, inventory_outcome, read_trace, require
from decoder import journal, page
from provision_vm import digest, owned_new
from virtualblock import NBDServer


SCOPE = ("Linux/ext4 KVM guest on EMULATED flush-honoring NBD volatile block device; "
         "not physical-device, host-power-loss, native SQL, or SDK durability qualification")


def save(path, document):
    with path.open("w", encoding="utf-8") as stream:
        json.dump(document, stream, indent=2, sort_keys=True)
        stream.write("\n")


def vm_inventory_outcomes(cut, marker_write, marker_sync):
    at = (cut[0], cut[1] == "after")
    if at < (marker_write, True):
        return ("old",)
    if at >= (marker_sync, True):
        return ("new",)
    # Kernel writeback can persist a complete marker before fsync returns.
    # Unlike process-only cuts, unflushed blocks may also be lost here.
    return ("old", "new")


def copy_image(source, destination):
    # Reserve the destination exclusively before handing our own file to cp.
    # Reflink is only a copy optimization, not a persistence/fault-model change.
    with destination.open("xb"):
        pass
    subprocess.run(["cp", "--reflink=auto", "--sparse=always", "--", str(source), str(destination)],
                   check=True, timeout=120)
    with destination.open("rb") as stream:
        os.fsync(stream.fileno())


class Campaign:
    def __init__(self, args):
        self.args = args
        self.guest = args.guest.resolve(strict=True)
        self.metadata = json.loads((self.guest / "guest.json").read_text())
        require(self.metadata.get("version") == 1, "unsupported guest metadata version")
        require(self.metadata["mode"] in ("native-probe", "inventory-sql", "custom-argv"), "unsupported guest scenario")
        self.snapshots = crash_images() if self.metadata["mode"] == "inventory-sql" else None
        require(digest(self.guest / "vmlinuz") == self.metadata["kernel_sha256"], "kernel digest changed")
        require(digest(self.guest / "initramfs.cpio") == self.metadata["initramfs_sha256"], "initramfs digest changed")
        require(os.access("/dev/kvm", os.R_OK | os.W_OK), "read/write /dev/kvm access is required; no TCG fallback")
        self.output = owned_new(args.output)
        self.cases = self.output / "cases"
        self.cases.mkdir()
        self.count = 0
        self.image_bytes = 0
        self.document = {"version": 1, "status": "running", "scope": SCOPE,
                         "mode": self.metadata["mode"], "smoke_only": args.smoke,
                         "physical_power_loss_qualified": False, "sql_qualified": False,
                         "native_qualification_changed": False, "qualified_durable": 0,
                         "qualified_primitives": 0, "guest": self.metadata, "cases": 0,
                         "cut_contract": "guest process group held at selected syscall edge; freeze NBD, SIGKILL QEMU, discard volatile sectors",
                         "inflight_flush_policy": "a persistence operation already executing at freeze may finish; timestamps retained",
                         "cut_latency_scope": "host marker receipt to freeze/kill is timestamped; guest serial transport latency is unmeasured and background I/O may occur before receipt",
                         "cut_scope": "mutation edges and first-reopen verify edges; ext4 mount replay is real but not syscall-instrumented",
                         "recovery_cut_depth": 0 if args.smoke else 1,
                         "limits": {"vm_seconds": args.timeout, "console_bytes": args.log_limit,
                                    "telemetry_bytes": args.trace_limit, "max_cases": args.max_cases,
                                    "pending_bytes": args.pending_mib * 1024 * 1024,
                                    "nbd_requests_per_vm": args.request_limit,
                                    "logical_image_bytes": args.storage_gib * 1024 ** 3}}
        self.qemu = shutil.which("qemu-system-x86_64")
        require(self.qemu is not None, "qemu-system-x86_64 is required")
        result = subprocess.run([self.qemu, "--version"], check=True, capture_output=True, timeout=10)
        self.document["qemu_version"] = result.stdout.decode("utf-8")
        save(self.output / "evidence.json", self.document)

    def allocate_image(self, path, source=None):
        size = source.stat().st_size if source else self.args.image_mib * 1024 * 1024
        require(self.image_bytes + size <= self.args.storage_gib * 1024 ** 3,
                "logical image storage bound exhausted; evidence remains incomplete")
        self.image_bytes += size
        if source:
            copy_image(source, path)
        else:
            with path.open("xb") as stream:
                stream.truncate(size)
            command = ["mkfs.ext4", "-F", "-q", "-b", "4096", "-E",
                       "lazy_itable_init=0,lazy_journal_init=0,nodiscard", str(path)]
            result = subprocess.run(command, capture_output=True, timeout=120, check=False)
            save(path.parent / "mkfs.json", {"command": command, "returncode": result.returncode,
                                            "stdout": result.stdout.decode("utf-8", errors="replace"),
                                            "stderr": result.stderr.decode("utf-8", errors="replace")})
            require(result.returncode == 0, "mkfs.ext4 failed")
            with path.open("rb") as stream:
                os.fsync(stream.fileno())

    def run_vm(self, operation, image, *, cut=None, expected_inventory=(), observe_journal=False):
        require(self.count < self.args.max_cases, "VM case count limit exhausted")
        number = self.count
        self.count += 1
        directory = self.cases / f"c{number:06d}"
        directory.mkdir()
        event_path, nbd_path = directory / "events.sock", directory / "nbd.sock"
        require(len(os.fsencode(event_path)) <= 100 and len(os.fsencode(nbd_path)) <= 100,
                "output path is too long for owned Unix sockets; use a shorter repository output path")
        listener = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        listener.bind(str(event_path))
        listener.listen(1)
        listener.setblocking(False)
        server = NBDServer(image, nbd_path, pending_limit=self.args.pending_mib * 1024 * 1024,
                           request_limit=self.args.request_limit, timeout=self.args.timeout)
        append = f"console=ttyS0,115200 rdinit=/init panic=-1 gs_operation={operation}"
        if cut:
            append += f" gs_cut={cut[0]} gs_edge={cut[1]}"
        if observe_journal:
            append += " gs_observe=journal"
        escape = lambda value: str(value).replace(",", ",,")
        command = [self.qemu, "-no-user-config", "-nodefaults", "-machine", "q35,accel=kvm",
                   "-cpu", "host", "-smp", "1", "-m", "512M", "-display", "none",
                   "-monitor", "none", "-nic", "none", "-no-reboot", "-kernel", str(self.guest / "vmlinuz"),
                   "-initrd", str(self.guest / "initramfs.cpio"), "-append", append,
                   "-blockdev", "driver=nbd,node-name=disk,server.type=unix,server.path=" + escape(nbd_path)
                   + ",export=,cache.direct=off,cache.no-flush=off",
                   "-device", "virtio-blk-pci,drive=disk,write-cache=on,discard=off,write-zeroes=off,num-queues=1,rerror=report,werror=report",
                   "-serial", "stdio", "-chardev", "socket,id=events,path=" + escape(event_path) + ",server=off",
                   "-serial", "chardev:events"]
        record = {"operation": operation, "image": str(image.relative_to(self.output)),
                  "cut": {"event": cut[0], "edge": cut[1]} if cut else None,
                  "command": command, "status": "running", "scope": SCOPE,
                  "events": [], "stdout_hex": None, "stderr_hex": None,
                  "target_returncode": None, "vm_cut": False, "clean_shutdown": False}
        save(directory / "run.json", record)
        selector = selectors.DefaultSelector()
        process = None
        connection = None
        streams = {}
        telemetry = bytearray()
        telemetry_bytes = 0
        trace = (directory / "trace.jsonl").open("xb")
        serial_log = (directory / "events.jsonl").open("xb")
        started = time.monotonic()
        failure = None
        try:
            process = subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                       stderr=subprocess.PIPE)
            record["qemu_pid"] = process.pid
            selector.register(listener, selectors.EVENT_READ, "accept")
            for name, stream in (("console", process.stdout), ("qemu-stderr", process.stderr)):
                os.set_blocking(stream.fileno(), False)
                selector.register(stream, selectors.EVENT_READ, name)
                streams[name] = [(directory / (name + ".log")).open("xb"), 0]
            deadline = started + self.args.timeout
            while selector.get_map():
                require(time.monotonic() < deadline, f"VM deadline exceeded: {directory}")
                for key, _ in selector.select(timeout=min(0.25, max(0, deadline - time.monotonic()))):
                    name = key.data
                    if name == "accept":
                        connection, _ = listener.accept()
                        connection.setblocking(False)
                        selector.unregister(listener)
                        listener.close()
                        selector.register(connection, selectors.EVENT_READ, "events")
                        continue
                    if name == "events":
                        block = connection.recv(65536)
                    else:
                        block = os.read(key.fileobj.fileno(), 65536)
                    if not block:
                        selector.unregister(key.fileobj)
                        if name == "events":
                            connection.close()
                        continue
                    if name != "events":
                        target, count = streams[name]
                        require(count + len(block) <= self.args.log_limit, f"bounded {name} log exceeded")
                        target.write(block)
                        streams[name][1] += len(block)
                        continue
                    telemetry_bytes += len(block)
                    require(telemetry_bytes <= self.args.trace_limit, "bounded serial telemetry exceeded")
                    telemetry.extend(block)
                    while b"\n" in telemetry:
                        line, _, remainder = telemetry.partition(b"\n")
                        telemetry = bytearray(remainder)
                        require(len(line) <= 524416, "serial record bound exceeded")
                        item = json.loads(line)
                        require(isinstance(item, dict), "serial record is not an object")
                        serial_log.write(line + b"\n")
                        if "event" in item:
                            trace.write(line + b"\n")
                            record["events"].append(item)
                        elif item == {"vm_cut": 86}:
                            # Freeze first, before validation/logging/VM teardown:
                            # no queued late background FLUSH may start afterwards.
                            record["marker_received_ns"] = time.monotonic_ns()
                            record["powercut_block_state"] = server.freeze()
                            record["qemu_kill_requested_ns"] = time.monotonic_ns()
                            process.kill()
                            record["vm_cut"] = True
                            require(cut is not None, "unexpected VM cut marker")
                            require(record["events"] and record["events"][-1]["event"] == cut[0]
                                    and record["events"][-1]["edge"] == cut[1], "cut marker has wrong syscall boundary")
                        elif set(item) in ({"stdout_hex"}, {"stderr_hex"}, {"identity_hex"}, {"journal_hex"}):
                            field = next(iter(item))
                            name = field.removesuffix("_hex")
                            artifact = name in ("identity", "journal")
                            if artifact:
                                require(observe_journal and record.get("mounted") and not record["events"]
                                        and record["target_returncode"] is None, "unexpected or late journal observation")
                            require(isinstance(item[field], str), "invalid target stream")
                            data = bytes.fromhex(item[field])
                            require(len(data) <= (262144 if artifact else 65536), "target stream exceeds byte bound")
                            with (directory / name).open("xb") as stream:
                                stream.write(data)
                            if artifact:
                                record.setdefault("pre_recovery_artifacts", {})[name] = digest(directory / name)
                            else:
                                record[field] = item[field]
                        elif set(item) == {"result"}:
                            require(type(item["result"]) is int and 0 <= item["result"] <= 255
                                    and record["target_returncode"] is None, "invalid target result")
                            record["target_returncode"] = item["result"]
                        elif item == {"clean_shutdown": True}:
                            require(not record["clean_shutdown"], "duplicate shutdown marker")
                            record["clean_shutdown"] = True
                        elif set(item) == {"mounted", "operation"}:
                            require(item == {"mounted": "ext4", "operation": operation}, "wrong mounted operation")
                            require(not record.get("mounted"), "duplicate mount marker")
                            record["mounted"] = True
                        else:
                            raise CampaignError(f"guest failure or unknown telemetry: {item}")
                    require(len(telemetry) <= 524416, "incomplete serial record exceeds bound")
                if process.poll() is not None:
                    # If QEMU failed before connecting its serial client, the
                    # listener will never become readable. Do not wait forever.
                    if listener.fileno() >= 0:
                        selector.unregister(listener)
                        listener.close()
            require(not telemetry, "truncated serial telemetry")
            record["qemu_returncode"] = process.wait(timeout=5)
            require(server.error is None, f"NBD worker failed: {server.error}")
            require(record.get("mounted"), "guest never mounted ext4")
            if cut:
                require(record["vm_cut"] and record["qemu_returncode"] == -signal.SIGKILL,
                        "requested VM powercut was not observed")
                require(record["target_returncode"] is None and not record["clean_shutdown"],
                        "cut target returned or performed a clean shutdown")
            else:
                require(not record["vm_cut"] and record["qemu_returncode"] == 0
                        and record["clean_shutdown"], "guest did not shut down cleanly")
                require(record["target_returncode"] == 0, f"target failed: {record['target_returncode']}")
                require(record["stdout_hex"] is not None and record["stderr_hex"] is not None,
                        "guest target output missing")
            if observe_journal:
                require(record.get("pre_recovery_artifacts", {}).keys() == {"identity", "journal"},
                        "durable journal observation missing")
                identity = (directory / "identity").read_bytes()
                header = page.decode_common_page(identity, 0, 0)
                require(header.type_id == page.IDENTITY and identity[64:72] == b"GOOSESQL",
                        "journal observation has no database identity")
                envelope = journal.decode((directory / "journal").read_bytes(), identity[80:96])
                record["durable_inventory"] = "new" if envelope.committed else "old"
            trace.flush()
            events = (read_trace(directory / "trace.jsonl", self.args.trace_limit, cut=cut)
                      if operation in ("mutate", "verify") else [])
            if expected_inventory:
                record["expected_inventory"] = expected_inventory
                record["inventory"] = inventory_outcome(bytes.fromhex(record["stdout_hex"]),
                                                        self.snapshots, *expected_inventory)
            record["status"] = "completed"
        except BaseException as error:
            record["status"] = "failed"
            record["failure"] = str(error)
            failure = error
        finally:
            if process is not None and process.poll() is None:
                # Failure cleanup also freezes before VM kill; never flush on
                # error paths and never label cleanup as a successful case.
                record["failure_block_state"] = server.freeze()
                process.kill()
                process.wait(timeout=10)
            record["nbd_close"] = server.close()
            save(directory / "nbd.json", {"requests": server.records,
                                          "error": str(server.error) if server.error else None})
            record["elapsed_seconds"] = time.monotonic() - started
            trace.close()
            serial_log.close()
            for stream, _ in streams.values():
                stream.close()
            selector.close()
            listener.close()
            if connection is not None:
                connection.close()
            if process is not None:
                process.stdout.close()
                process.stderr.close()
            save(directory / "run.json", record)
            self.document["cases"] = self.count
            self.document["logical_image_bytes"] = self.image_bytes
            save(self.output / "evidence.json", self.document)
        if failure is not None:
            raise failure
        return {"directory": str(directory.relative_to(self.output)), "events": events,
                "stdout": bytes.fromhex(record["stdout_hex"]) if record["stdout_hex"] is not None else None,
                "inventory": record.get("inventory"), "durable_inventory": record.get("durable_inventory")}

    def verify(self, image, expected=None):
        uncertain = self.snapshots is not None and len(expected) == 2
        result = self.run_vm("verify", image, observe_journal=uncertain)
        if self.snapshots is not None:
            if uncertain:
                expected = (result["durable_inventory"],)
            report = self.run_vm("report", image, expected_inventory=expected)
            result["inventory"] = report["inventory"]
        elif self.metadata["mode"] == "native-probe":
            require(result["stdout"] in (b"old\n", b"new\n"), "native probe did not observe exact old/new eight-byte state")
            if expected is not None:
                require(result["stdout"] == expected, "uninterrupted native probe publication disagrees")
        return result

    def replay(self, image, observed):
        for expected in (observed, "new"):
            result = self.run_vm("mutate", image)
            if expected == "new":
                require(not any(event["operation"] in WRITES for event in result["events"]),
                        "UUID replay wrote data for a committed order")
            self.verify(image, ("new",))

    def run(self):
        seed = self.output / "seed.raw"
        self.allocate_image(seed)
        self.run_vm("init", seed)
        self.verify(seed, ("old",) if self.snapshots is not None else b"old\n")
        baseline_image = self.output / "baseline.raw"
        self.allocate_image(baseline_image, seed)
        baseline = self.run_vm("mutate", baseline_image)
        if self.snapshots is not None:
            marker_write, marker_sync = commit_boundary(baseline["events"])
            self.document.update(marker_write_event=marker_write, marker_sync_event=marker_sync)
            self.verify(baseline_image, ("new",))
            self.replay(baseline_image, "new")
        else:
            self.verify(baseline_image, b"new\n")
        MUTATING_OPS = {"pwrite", "pwrite64", "ftruncate", "ftruncate64", "fsync", "fdatasync",
                        "renameat", "renameat2", "unlinkat"}
        if self.args.smoke:
            # Select from actually observed writes, never assume a boundary
            # number or fabricate the old/new recovery result.
            writes = [event for event in baseline["events"]
                      if event["edge"] == "after" and event["operation"] in WRITES]
            require(writes, "smoke scenario has no observed mutation write boundary")
            cuts = [(writes[0]["event"], "after")]
        elif self.args.commit_boundaries:
            cuts = [(event["event"], event["edge"]) for event in baseline["events"]
                    if event["operation"] in MUTATING_OPS]
            require(cuts, "commit-boundaries scenario has no mutating/sync events")
            self.document["cut_scope"] = "all mutating/sync/publication/unlink edges in mutation and recovery; ext4 mount replay is real"
        else:
            cuts = [(event["event"], event["edge"]) for event in baseline["events"]]
        self.document["mutation_boundary_count"] = len(cuts)
        if self.args.dedup_recovery:
            self.document["recovery_dedup"] = "full nested recovery power-cut sweep executed once per unique (recovery_mutating_trace, outcome); all mutation boundaries executed"
            self.document["recovery_sweeps_executed"] = 0
            self.document["recovery_sweeps_deduped"] = 0
        seen_recovery = {}
        for index, cut in enumerate(cuts):
            crashed = self.output / f"m{index:05d}.raw"
            self.allocate_image(crashed, seed)
            mutation = self.run_vm("mutate", crashed, cut=cut)
            compare_prefix(mutation["events"], baseline["events"])
            reopened = self.output / f"v{index:05d}.raw"
            self.allocate_image(reopened, crashed)
            expected = vm_inventory_outcomes(cut, marker_write, marker_sync) if self.snapshots is not None else None
            recovery = self.verify(reopened, expected)
            if self.snapshots is not None:
                self.replay(reopened, recovery["inventory"])
            if self.args.smoke:
                continue
            recovery_events = ([event for event in recovery["events"] if event["operation"] in MUTATING_OPS]
                               if self.args.commit_boundaries else recovery["events"])
            if self.args.dedup_recovery and recovery_events:
                phase_bucket = ("pre_marker" if cut[0] < marker_write else
                                "marker_window" if cut[0] <= marker_sync else "post_marker") if self.snapshots is not None else "probe"
                sig = (phase_bucket, recovery.get("inventory"),
                       tuple((e["operation"], e["edge"], e.get("offset"), e.get("length")) for e in recovery_events))
                if sig in seen_recovery:
                    self.document["recovery_sweeps_deduped"] += 1
                    continue
                seen_recovery[sig] = index
                self.document["recovery_sweeps_executed"] += 1
            for recovery_index, event in enumerate(recovery_events):
                recovery_image = self.output / f"r{index:05d}-{recovery_index:04d}.raw"
                self.allocate_image(recovery_image, crashed)
                interrupted = self.run_vm("verify", recovery_image, cut=(event["event"], event["edge"]))
                compare_prefix(interrupted["events"], recovery["events"])
                if self.snapshots is not None:
                    final = self.verify(recovery_image, (recovery["inventory"],))
                    self.replay(recovery_image, final["inventory"])
                elif self.metadata["mode"] == "native-probe":
                    final = self.verify(recovery_image)
                    require(final["stdout"] == recovery["stdout"], "read-only interrupted reopen changed publication")
                else:
                    self.verify(recovery_image)
        self.document["status"] = "passed"
        self.document["conclusion"] = ("Scenario oracle satisfied only for the recorded emulated-device cases; "
                                       "no hardware or native SQL durability certification")
        save(self.output / "evidence.json", self.document)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--guest", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--smoke", action="store_true")
    parser.add_argument("--commit-boundaries", action="store_true",
                        help="cut every mutating/sync/rename/unlink boundary in mutation and recovery")
    parser.add_argument("--dedup-recovery", action="store_true",
                        help="run nested recovery cut sweep once per unique (phase, outcome, recovery trace)")
    parser.add_argument("--timeout", type=int, default=120)
    parser.add_argument("--log-limit", type=int, default=2 * 1024 * 1024)
    parser.add_argument("--trace-limit", type=int, default=16 * 1024 * 1024)
    parser.add_argument("--request-limit", type=int, default=100000)
    parser.add_argument("--max-cases", type=int, default=2000)
    parser.add_argument("--pending-mib", type=int, default=64)
    parser.add_argument("--image-mib", type=int, default=64)
    parser.add_argument("--storage-gib", type=int, default=32)
    args = parser.parse_args()
    for name in ("timeout", "log_limit", "trace_limit", "request_limit", "max_cases", "pending_mib", "storage_gib"):
        require(getattr(args, name) > 0, f"{name} must be positive")
    require(32 <= args.image_mib <= 1024, "image-mib must be between 32 and 1024")
    campaign = None
    try:
        campaign = Campaign(args)
        campaign.run()
    except (CampaignError, OSError, ValueError, subprocess.SubprocessError, KeyboardInterrupt) as error:
        if campaign is not None:
            campaign.document["status"] = "failed"
            campaign.document["failure"] = str(error)
            save(campaign.output / "evidence.json", campaign.document)
        print(f"powercut campaign failed: {error}", file=sys.stderr)
        return 1
    print(campaign.output / "evidence.json")
    return 0


if __name__ == "__main__":
    sys.exit(main())
