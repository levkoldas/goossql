#!/usr/bin/env python3
"""Linux process-only cuts for initial creation, backup, restore, and compaction.

Creation uses a new path; administrative commands also replace a closed,
authenticated inventory database.

Run with --interposer, --inventory, --report and a new --output directory.
An unqualified adapter must fail fixture creation; no native SQL is skipped or
substituted. The interposer exits the process, leaving the kernel/cache alive;
this does not qualify the native adapter or model a VM/hardware power cut.
"""

import argparse
import math
import os
from pathlib import Path
import re
import stat
import sys

from campaign import (
    CRASH_UUID, PREFIX_KEYS, SYNCS, WRITES, Campaign, CampaignError,
    compare_prefix, copy_namespace, cut_outcome, existing_file, namespace_digest,
    require, save_json,
)
from inventory_wire import crash_images


ACTIONS = ("create-empty", "backup", "restore", "compact")
DATABASE = "inventory.gs"
MUTATIONS = WRITES | {"ftruncate", "ftruncate64"}
JOURNAL = DATABASE + ".gsjournal"
STAGE_NAME = re.compile(r"\.gs-temp-[0-9a-f]{32}")


def file_key(entry):
    return entry["device"], entry["inode"]


def publication_boundary(baseline, *, replacement=False):
    """Identify one publication and both barriers by descriptor role.

    Linux uses renameat for replacement and renameat2 for no-replace
    publication. The trace records their shared parent fd but not their
    basenames, so the on-disk result links the rename to the destination.
    """
    completed = baseline[1::2]
    renames = [event for event in completed if event["operation"] in ("renameat", "renameat2")
               and event["result"] == 0]
    operation = "renameat" if replacement else "renameat2"
    require(len(renames) == 1 and renames[0]["operation"] == operation,
            f"publication baseline must contain one successful {operation} and no other successful rename")
    rename = renames[0]
    changes = [event for event in completed if event["operation"] in MUTATIONS]
    require(any(event["operation"] in WRITES and event["result"] > 0 for event in changes),
            "publication baseline did not write a staged image")
    stage_fd = changes[0]["fd"]
    parent_fd = rename["fd"]
    require(stage_fd != parent_fd and all(event["fd"] == stage_fd and event["event"] < rename["event"]
                                         for event in changes),
            "publication baseline must mutate one staged image, only before rename")

    stage_sync = None
    for event in completed[changes[0]["event"] - 1:rename["event"] - 1]:
        if event["fd"] != stage_fd:
            continue
        require(event["operation"] != "close", "staged image descriptor closed before publication")
        if event["event"] > changes[-1]["event"] and event["operation"] in SYNCS and event["result"] == 0:
            stage_sync = event["event"]
    require(stage_sync is not None, "staged image descriptor was not synced after its last mutation and before rename")

    for event in completed[rename["event"]:]:
        if event["operation"] == "close" and event["fd"] in (stage_fd, parent_fd):
            break
        if event["fd"] == parent_fd and event["operation"] == "fsync" and event["result"] == 0:
            return {"staged_file_sync_event": stage_sync, "rename_event": rename["event"],
                    "staged_file_first_mutation_event": changes[0]["event"],
                    "rename_operation": operation,
                    "destination_directory_sync_event": event["event"]}
    raise CampaignError("rename parent descriptor was not synced after publication")


def compare_publication_prefix(actual, baseline):
    compare_prefix(actual, baseline)
    # Descriptor numbers can shift between processes. Their within-process
    # lifetimes, including the link from mutations/rename to sync, cannot.
    seen_actual, seen_baseline = {}, {}
    for observed, reference in zip(actual, baseline):
        observed_fd, reference_fd = observed["fd"], reference["fd"]
        if observed["edge"] == "before":
            start = observed["event"]
            require(seen_actual.setdefault(observed_fd, start) == seen_baseline.setdefault(reference_fd, start),
                    f"trace descriptor role divergence at event {start}")
        elif observed["operation"] == "close" and observed["result"] == 0:
            del seen_actual[observed_fd]
            del seen_baseline[reference_fd]


def destination_present(path, *, published, replacement=False):
    try:
        entry = path.lstat()
    except FileNotFoundError:
        require(not replacement or published, f"old destination missing before successful rename: {path}")
        require(not published, f"destination missing after successful rename: {path}")
        return False
    require(published or replacement, f"destination present before successful rename: {path}")
    require(stat.S_ISREG(entry.st_mode) and entry.st_nlink == 1,
            f"destination is not an independent regular file: {path}")
    return True


def source_snapshot(root):
    # The inventory fixture is a flat native namespace. Compare content and
    # presence, plus identity/timestamps to catch equal-byte rewrites or a
    # transient sidecar creation/removal that changes the directory itself.
    def identity(path):
        entry = path.lstat()
        return {"device": entry.st_dev, "inode": entry.st_ino, "mode": entry.st_mode,
                "links": entry.st_nlink, "mtime_ns": entry.st_mtime_ns, "ctime_ns": entry.st_ctime_ns}

    directory = identity(root)
    require(stat.S_ISDIR(directory["mode"]), f"source namespace is not an independent directory: {root}")

    entries = {path.name: identity(path) for path in root.iterdir()}
    require(all(stat.S_ISREG(entry["mode"]) for entry in entries.values()),
            f"unexpected nonregular entry in source namespace: {root}")
    return {"directory": directory, "entries": entries, "files": namespace_digest(root)}


class PublicationCampaign(Campaign):
    def __init__(self, args):
        super().__init__(args)
        self.document.update(
            scope="real Linux process-only interruption of new-path and replacement native publication; not VM or hardware power loss",
            cut_scope="before and after every event of each scenario's clean baseline",
            operation_agreement=[*PREFIX_KEYS, "descriptor lifetime"],
            descriptor_comparison="roles match per lifetime, not by numeric descriptor across processes",
            operation_uuid=CRASH_UUID, publications={},
        )
        for key in ("recovery_cut_depth", "sync_eio_cases", "commit_unknown_cases"):
            del self.document[key]
        save_json(self.output / "evidence.json", self.document)

    def command(self, action, root):
        if action in ACTIONS:
            command = [str(self.args.inventory), action]
            if action != "create-empty":
                command.append(str(root / "source" / DATABASE))
            command.append(str(root / "destination" / DATABASE))
            return command
        return super().command(action, root)

    def prepare(self, state, source, *, old_seed=None):
        _, root, case = state
        destination = root / "destination"
        if old_seed is None:
            destination.mkdir()
            destination_present(destination / DATABASE, published=False)
        else:
            seed, authenticated = old_seed
            copy_namespace(seed, destination)
            destination_present(destination / DATABASE, published=False, replacement=True)
            before = source_snapshot(destination)
            require(before["files"] == authenticated["files"],
                    "old destination does not match the authenticated seed")
            require(file_key(before["entries"][DATABASE]) != file_key(authenticated["entries"][DATABASE]),
                    "old destination aliases its seed")
            case["old_destination"] = {"seed": str(seed), "before": before}
        if source is not None:
            owned = root / "source"
            copy_namespace(source, owned)
            source_before = source_snapshot(owned)
            case["source_namespace"] = {"path": str(owned), "before": source_before}
            if old_seed is not None:
                require(file_key(before["entries"][DATABASE]) not in
                        {file_key(entry) for entry in source_before["entries"].values()},
                        "old destination aliases the source namespace")

    def check_source(self, state):
        _, root, case = state
        source = case.get("source_namespace")
        if source is not None:
            source["after"] = source_snapshot(root / "source")
            require(source["after"] == source["before"], "source database or its namespace changed during publication")

    def verify_inventory(self, state, snapshots, *, expected="new"):
        # Start with the standalone read-only report, before any writable
        # reopen could recover a journal. Reconcile also runs GS_INTEGRITY_FULL.
        self.snapshot(state, "typed-report", snapshots, expected)
        self.run(state, "reconcile", "full-integrity", traced=False)

    def verify_replacement(self, root, case, *, published, stage_expected):
        old = case.get("old_destination")
        require(old is not None, "replacement has no authenticated old destination")
        before, after = old["before"], source_snapshot(root)
        case["destination"]["namespace"] = after
        require(file_key(before["directory"]) == file_key(after["directory"]),
                "replacement changed the destination directory identity")
        # A killed process can leave its one unpublished stage, but it cannot
        # change an existing name other than the database at the rename edge.
        extra = after["entries"].keys() - before["entries"].keys()
        require(not extra or (not published and len(extra) == 1 and
                              STAGE_NAME.fullmatch(next(iter(extra)))),
                f"unexpected replacement destination names: {sorted(extra)}")
        require(not stage_expected or extra, "staged image missing before replacement rename")
        require(before["entries"].keys() <= after["entries"].keys(),
                "replacement removed a pre-existing destination name")
        retained = before["entries"].keys() - ({DATABASE} if published else set())
        for name in retained:
            require(before["entries"][name] == after["entries"][name] and
                    before["files"][name] == after["files"][name],
                    f"replacement changed retained destination file: {name}")

        prior_keys = {file_key(entry) for entry in before["entries"].values()}
        source = case.get("source_namespace")
        if source is not None:
            prior_keys.update(file_key(entry) for entry in source["before"]["entries"].values())
        for name in ({DATABASE} if published else extra):
            entry = after["entries"][name]
            require(entry["links"] == 1 and file_key(entry) not in prior_keys,
                    f"replacement image is not a separate file: {name}")
        if published:
            require(after["files"][DATABASE] != before["files"][DATABASE],
                    "published replacement has the old destination bytes")
        return after

    def verify_destination(self, state, action, snapshots, *, published, replacement=False, stage_expected=False):
        directory, root, case = state
        root = root / "destination"
        path = root / DATABASE
        require(not replacement or action != "create-empty", "creation cannot be a replacement scenario")
        expected = ("empty" if action == "create-empty" else "new") if published else (
            "old" if replacement else "absent")
        observation = {"path": str(path), "expected": expected}
        case["destination"] = observation
        observation["present"] = destination_present(path, published=published, replacement=replacement)
        journal = root / JOURNAL
        require(not os.path.lexists(journal), f"unexpected destination recovery journal: {journal}")
        target = directory, root, case
        if replacement:
            interrupted = self.verify_replacement(root, case, published=published, stage_expected=stage_expected)
            self.verify_inventory(target, snapshots, expected=expected)
            require(source_snapshot(root) == interrupted, "inspection changed the replacement namespace")
        elif published and action == "create-empty":
            self.run(target, "inspect-empty", "inspect-empty", traced=False)
        elif published:
            self.verify_inventory(target, snapshots)

    def verify_cut(self, state, action, snapshots, baseline, boundary, cut, *, replacement):
        trace, _ = self.run(state, action, "publication", cut=cut, allow=(86,))
        self.check_source(state)
        compare_publication_prefix(trace, baseline)
        rename = boundary["rename_event"]
        published = cut_outcome(cut, rename) == "new"
        self.verify_destination(state, action, snapshots, published=published, replacement=replacement,
                                stage_expected=replacement and not published and
                                cut[0] >= boundary["staged_file_first_mutation_event"])

    def execute(self):
        snapshots = crash_images()
        with self.case("fixture", kind="seed") as state:
            self.run(state, "create", "create", traced=False)
            self.run(state, "place", "place", traced=False)
            self.verify_inventory(state, snapshots)
            fixture = state[1]
        with self.case("old-destination", kind="native-replacement-seed") as state:
            self.run(state, "create", "create", traced=False)
            root = state[1]
            destination_present(root / DATABASE, published=False, replacement=True)
            seed_snapshot = source_snapshot(root)
            require(seed_snapshot["entries"].keys() == {DATABASE, DATABASE + ".gslock"},
                    "old destination seed must have only the database and its persistent lock")
            self.verify_inventory(state, snapshots, expected="old")
            require(source_snapshot(root) == seed_snapshot, "inspection changed the old destination seed")
            old_seed = root, seed_snapshot
        with self.case("restore-source", kind="native-backup-seed", source_fixture=str(fixture)) as state:
            self.prepare(state, fixture)
            self.run(state, "backup", "prepare-backup", traced=False)
            self.check_source(state)
            self.verify_destination(state, "backup", snapshots, published=True)
            backup = state[1] / "destination"
        for action in ACTIONS:
            source = None if action == "create-empty" else backup if action == "restore" else fixture
            self.publication_matrix(action, source, snapshots, None)
            if action != "create-empty":
                self.publication_matrix(action, source, snapshots, old_seed)
        self.document["status"] = "passed"

    def publication_matrix(self, action, source, snapshots, old_seed):
        replacement = old_seed is not None
        scenario = f"{action}-{'replace' if replacement else 'new-path'}"
        metadata = {"action": action, "scenario": scenario, "replacement": replacement,
                    "source_fixture": str(source) if source is not None else None}
        with self.case(f"{scenario}-baseline", kind="publication-baseline", **metadata) as state:
            self.prepare(state, source, old_seed=old_seed)
            baseline, _ = self.run(state, action, "publication")
            self.check_source(state)
            boundary = publication_boundary(baseline, replacement=replacement)
            state[2]["publication_boundary"] = boundary
            self.verify_destination(state, action, snapshots, published=True, replacement=replacement)
        evidence = {**metadata, **boundary, "baseline_events": baseline[-1]["event"], "verified_cuts": 0}
        self.document["publications"][scenario] = evidence
        for event in baseline[::2]:
            number = event["event"]
            for edge in ("before", "after"):
                cut = number, edge
                with self.case(f"{scenario}-{number:06d}-{edge}", kind="publication-cut",
                               event=number, edge=edge, **metadata) as state:
                    self.prepare(state, source, old_seed=old_seed)
                    self.verify_cut(state, action, snapshots, baseline, boundary, cut, replacement=replacement)
                evidence["verified_cuts"] += 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.set_defaults(mode="publication", probe=None)
    parser.add_argument("--interposer", type=existing_file, required=True)
    parser.add_argument("--inventory", type=existing_file, required=True)
    parser.add_argument("--report", type=existing_file, required=True)
    parser.add_argument("--output", type=Path, required=True, help="new directory; its parent must exist")
    parser.add_argument("--timeout", type=float, default=30.0, help="seconds per subprocess")
    parser.add_argument("--log-limit", type=int, default=65536, help="maximum bytes per stdout/stderr stream")
    parser.add_argument("--trace-limit", type=int, default=64 * 1024 * 1024, help="maximum trace bytes per command")
    args = parser.parse_args()
    if not sys.platform.startswith("linux"):
        parser.error("publication cuts require Linux /proc and LD_PRELOAD")
    for binary in (args.inventory, args.report):
        if not os.access(binary, os.X_OK):
            parser.error(f"not executable: {binary}")
    if not math.isfinite(args.timeout) or args.timeout <= 0 or args.log_limit <= 0 or args.trace_limit <= 0:
        parser.error("timeout and byte limits must be finite and positive")
    args.output = args.output.resolve()
    try:
        campaign = PublicationCampaign(args)
        try:
            campaign.execute()
        except BaseException as error:
            campaign.document.update(status="failed", error=f"{type(error).__name__}: {error}")
            raise
        finally:
            campaign.close()
    except (CampaignError, OSError) as error:
        print(f"publication campaign failed: {error}", file=sys.stderr)
        return 1
    print(f"publication process-interruption evidence: {args.output / 'evidence.json'}")
    print("power_loss_qualified=false; no native qualification changed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
