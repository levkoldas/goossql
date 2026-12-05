"""False-positive regressions for process-only publication evidence."""

import argparse
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

from campaign import CampaignError, cut_outcome
from inventory_wire import crash_images
from publication import (
    DATABASE, PublicationCampaign, compare_publication_prefix, destination_present,
    publication_boundary, source_snapshot,
)


def publication_trace(*, file_sync=7, parent_sync=5, parent_operation="fsync", late_parent_sync=False,
                      shift=0, rename_operation="renameat2"):
    operations = [
        ("pread64", 8, 0, 4096, 4096),
        ("pwrite64", 7, 0, 4096, 4096),
        ("fsync", 9, 0, 0, 0),
        ("pwrite64", 7, 4096, 4096, 4096),
        ("fsync", file_sync, 0, 0, 0),
        (rename_operation, 5, 0, 0, 0),
        (parent_operation, parent_sync, 0, 0, 0),
        ("close", 7, 0, 0, 0),
        ("close", 5, 0, 0, 0),
    ]
    if late_parent_sync:
        operations[6], operations[7] = operations[7], operations[6]
    trace = []
    for number, (operation, fd, offset, length, result) in enumerate(operations, 1):
        frame = dict(event=number, operation=operation, fd=fd + shift, offset=offset, length=length)
        trace.extend((dict(frame, edge="before", result=None, errno=None),
                      dict(frame, edge="after", result=result, errno=0)))
    return trace


class PublicationBoundary(unittest.TestCase):
    def test_wrong_namespace_state_at_rename_is_rejected(self):
        boundary = publication_boundary(publication_trace())
        rename = boundary["rename_event"]
        self.assertLess(boundary["staged_file_sync_event"], rename)
        self.assertGreater(boundary["destination_directory_sync_event"], rename)
        with tempfile.TemporaryDirectory() as temp:
            path = Path(temp) / DATABASE
            published_before = cut_outcome((rename, "before"), rename) == "new"
            published_after = cut_outcome((rename, "after"), rename) == "new"
            self.assertFalse(destination_present(path, published=published_before))
            with self.assertRaisesRegex(CampaignError, "missing after successful rename"):
                destination_present(path, published=published_after)
            path.write_bytes(b"wrong destination")
            with self.assertRaisesRegex(CampaignError, "present before successful rename"):
                destination_present(path, published=published_before)

    def test_replacement_requires_the_replacement_rename(self):
        publication_boundary(publication_trace(rename_operation="renameat"), replacement=True)
        with self.assertRaisesRegex(CampaignError, "successful renameat and"):
            publication_boundary(publication_trace(), replacement=True)
        with self.assertRaisesRegex(CampaignError, "successful renameat2"):
            publication_boundary(publication_trace(rename_operation="renameat"))

    def test_source_or_directory_sync_is_not_staged_file_sync(self):
        for fd in (5, 8, 9):
            with self.subTest(fd=fd), self.assertRaisesRegex(CampaignError, "staged image descriptor was not synced"):
                publication_boundary(publication_trace(file_sync=fd))

    def test_unrelated_or_late_sync_is_not_directory_barrier(self):
        for trace in (publication_trace(parent_sync=7), publication_trace(parent_operation="fdatasync"),
                      publication_trace(late_parent_sync=True)):
            with self.subTest(trace=trace), self.assertRaisesRegex(CampaignError, "rename parent descriptor was not synced"):
                publication_boundary(trace)

    def test_prefix_checks_descriptor_roles_despite_renumbering(self):
        baseline = publication_trace()
        # A valid before-sync prefix can use entirely different descriptor numbers.
        cut_prefix = publication_trace(shift=10)[:13]
        compare_publication_prefix(cut_prefix, baseline)
        with self.assertRaisesRegex(CampaignError, "trace descriptor role divergence at event 7"):
            compare_publication_prefix(publication_trace(shift=10, parent_sync=7)[:13], baseline)
        broken = publication_trace(shift=10)[:14]
        broken[-1].update(result=-1, errno=5)
        with self.assertRaisesRegex(CampaignError, "trace prefix divergence at record 14"):
            compare_publication_prefix(broken, baseline)

    def test_source_journal_namespace_is_not_ignored(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            (root / DATABASE).write_bytes(b"immutable database")
            journal = root / (DATABASE + ".gsjournal")
            journal.write_bytes(b"expected journal")
            before = source_snapshot(root)
            journal.write_bytes(b"unwanted journal")
            self.assertNotEqual(source_snapshot(root), before)


class PublicationEvidence(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)

    def executable(self, name, body):
        path = self.root / name
        path.write_text(f"#!{sys.executable}\n{body}\n", encoding="utf-8")
        path.chmod(0o700)
        return path

    def replacement(self, name, report, *, inventory=None):
        args = argparse.Namespace(
            mode="publication", inventory=inventory or self.executable(f"inventory-{name}", "raise SystemExit(0)"),
            probe=None, report=self.executable(f"report-{name}", f"import sys\nsys.stdout.buffer.write({report!r})"),
            interposer=Path(sys.executable), output=self.root / name, timeout=2,
            log_limit=65536, trace_limit=65536,
        )
        campaign = PublicationCampaign(args)
        self.addCleanup(campaign.close)
        seed = self.root / f"seed-{name}"
        seed.mkdir()
        (seed / DATABASE).write_bytes(b"old database bytes")
        (seed / (DATABASE + ".gslock")).touch()
        return campaign, (seed, source_snapshot(seed))

    def test_replacement_rename_edges_require_exact_typed_state(self):
        images = crash_images()
        for published, exact, wrong in ((False, "old", "new"), (True, "new", "old")):
            for report in (exact, wrong):
                with self.subTest(published=published, report=report):
                    campaign, seed = self.replacement(f"typed-{published}-{report}", images[report])
                    with campaign.case("rename-edge") as state:
                        campaign.prepare(state, None, old_seed=seed)
                        root = state[1] / "destination"
                        stage = root / (".gs-temp-" + "a" * 32)
                        stage.write_bytes(b"new database bytes")
                        if published:
                            stage.replace(root / DATABASE)
                        if report == exact:
                            campaign.verify_destination(state, "backup", images, published=published,
                                                        replacement=True, stage_expected=not published)
                        else:
                            with self.assertRaisesRegex(CampaignError,
                                                        f"expected {exact} inventory image; recovered {wrong}"):
                                campaign.verify_destination(state, "backup", images, published=published,
                                                            replacement=True, stage_expected=not published)

    def test_replacement_cannot_treat_an_absent_old_target_as_new_path(self):
        images = crash_images()
        campaign, seed = self.replacement("absent", images["old"])
        (seed[0] / DATABASE).unlink()
        with self.assertRaisesRegex(CampaignError, "old destination missing before successful rename"):
            with campaign.case("missing-seed") as state:
                campaign.prepare(state, None, old_seed=seed)
        with self.assertRaisesRegex(CampaignError, "replacement has no authenticated old destination"):
            with campaign.case("unauthenticated") as state:
                campaign.prepare(state, None)
                (state[1] / "destination" / DATABASE).write_bytes(b"new database bytes")
                campaign.verify_destination(state, "backup", images, published=True, replacement=True)

    def test_replacement_preserves_old_bytes_and_related_names_and_changes_identity(self):
        images = crash_images()
        for change, published, error in (
            ("rewrite", False, "changed retained destination file"),
            ("remove", False, "old destination missing before successful rename"),
            ("rename", False, "removed a pre-existing destination name"),
            ("overwrite", True, "image is not a separate file"),
            ("same-bytes", True, "has the old destination bytes"),
            ("source-inode", True, "image is not a separate file"),
            ("stranded-stage", True, "unexpected replacement destination names"),
            ("journal", True, "unexpected destination recovery journal"),
        ):
            with self.subTest(change=change):
                campaign, seed = self.replacement(change, images["new" if published else "old"])
                with campaign.case("bad-file") as state:
                    campaign.prepare(state, seed[0], old_seed=seed)
                    root = state[1] / "destination"
                    target = root / DATABASE
                    stage = root / (".gs-temp-" + "b" * 32)
                    if change in ("rewrite", "overwrite"):
                        target.write_bytes(b"changed bytes")
                    elif change == "remove":
                        target.unlink()
                    elif change == "rename":
                        (root / (DATABASE + ".gslock")).rename(stage)
                    elif change == "same-bytes":
                        stage.write_bytes(target.read_bytes())
                        stage.replace(target)
                    elif change == "source-inode":
                        (state[1] / "source" / DATABASE).replace(target)
                    elif change == "stranded-stage":
                        stage.touch()
                    elif change == "journal":
                        (root / (DATABASE + ".gsjournal")).touch()
                    with self.assertRaisesRegex(CampaignError, error):
                        campaign.verify_destination(state, "restore", images, published=published, replacement=True)

    def test_replacement_cuts_reject_wrong_exit_or_failed_rename(self):
        images = crash_images()
        baseline = publication_trace(rename_operation="renameat")
        boundary = publication_boundary(baseline, replacement=True)
        number = boundary["rename_event"]
        for edge, result, failed, error in (
            ("before", 0, False, r"exit 0, expected \(86,\)"),
            ("after", 1, False, r"exit 1, expected \(86,\)"),
            ("after", 86, True, f"trace prefix divergence at record {2 * number}"),
        ):
            name = f"status-{edge}-{result}"
            with self.subTest(edge=edge, result=result):
                events = baseline[:2 * number - (edge == "before")]
                if failed:
                    events[-1] = dict(events[-1], result=-1, errno=5)
                trace = "".join(json.dumps(event) + "\n" for event in events).encode("ascii")
                inventory = self.executable(f"inventory-{name}",
                    f"import os\nos.write(int(os.environ['GS_BOUNDARY_FD']), {trace!r})\nraise SystemExit({result})")
                campaign, seed = self.replacement(name, images["old" if edge == "before" else "new"],
                                                  inventory=inventory)
                with campaign.case("bad-status") as state:
                    campaign.prepare(state, None, old_seed=seed)
                    with self.assertRaisesRegex(CampaignError, error):
                        campaign.verify_cut(state, "compact", images, baseline, boundary,
                                            (number, edge), replacement=True)

    def test_after_rename_requires_exact_rows_and_full_integrity(self):
        images = crash_images()
        inventory = self.executable("inventory", "raise SystemExit(1)")
        for image, error in (("old", "expected new inventory image; recovered old"),
                             ("new", "full-integrity: exit 1")):
            with self.subTest(image=image):
                report = self.executable(f"report-{image}", f"import sys\nsys.stdout.buffer.write({images[image]!r})")
                args = argparse.Namespace(mode="publication", inventory=inventory, probe=None,
                                          report=report, interposer=inventory, output=self.root / image,
                                          timeout=2, log_limit=65536, trace_limit=65536)
                campaign = PublicationCampaign(args)
                self.addCleanup(campaign.close)
                with self.assertRaisesRegex(CampaignError, error):
                    with campaign.case("post-rename") as state:
                        campaign.prepare(state, None)
                        (state[1] / "destination" / DATABASE).touch()
                        campaign.verify_destination(state, "backup", images, published=True)

    def test_before_rename_rejects_a_stranded_authoritative_journal(self):
        args = argparse.Namespace(mode="publication", inventory=Path(sys.executable), probe=None,
                                  report=Path(sys.executable), interposer=Path(sys.executable),
                                  output=self.root / "evidence", timeout=2, log_limit=65536, trace_limit=65536)
        campaign = PublicationCampaign(args)
        self.addCleanup(campaign.close)
        with self.assertRaisesRegex(CampaignError, "unexpected destination recovery journal"):
            with campaign.case("pre-rename") as state:
                campaign.prepare(state, None)
                (state[1] / "destination" / (DATABASE + ".gsjournal")).write_bytes(b"journal")
                campaign.verify_destination(state, "create-empty", crash_images(), published=False)

    def test_qualification_rejection_preserves_failed_case(self):
        inventory = self.executable("inventory", "import sys\nprint('qualified_durable=0', file=sys.stderr)\nraise SystemExit(1)")
        output = self.root / "evidence"
        result = subprocess.run([sys.executable, str(Path(__file__).with_name("publication.py")),
                                 "--inventory", str(inventory), "--report", str(inventory),
                                 "--interposer", str(inventory), "--output", str(output)],
                                capture_output=True, check=False, timeout=3)
        self.assertEqual(result.returncode, 1, result.stderr.decode())
        evidence = json.loads((output / "evidence.json").read_text(encoding="utf-8"))
        self.assertEqual(evidence["status"], "failed")
        self.assertFalse(evidence["sql_qualified"])
        self.assertEqual(evidence["publications"], {})
        fixture = output / "cases" / "fixture"
        case = json.loads((fixture / "case.json").read_text(encoding="utf-8"))
        self.assertEqual(case["status"], "failed")
        run, = case["runs"]
        self.assertEqual(run["command"], [str(inventory), "create", str(fixture / "root" / DATABASE)])
        self.assertEqual(run["returncode"], 1)
        self.assertEqual((fixture / run["stderr"]).read_text(encoding="utf-8"), "qualified_durable=0\n")


if __name__ == "__main__":
    unittest.main()
