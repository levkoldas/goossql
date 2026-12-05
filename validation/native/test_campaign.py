"""Regression cases for the process-crash SQL outcome oracle."""

import unittest

from campaign import CampaignError, commit_boundary, cut_outcome, inventory_outcome
from inventory_wire import crash_images
from powercut import vm_inventory_outcomes


def mutation_trace(*, second_offset=18432, sync_fd=6):
    operations = [
        ("pread64", 5, 0, 4096, 4096),
        ("pwrite64", 6, 0, 4096, 4096),
        ("pwrite64", 6, 4096, 12288, 12288),
        ("fsync", 6, 0, 0, 0),
        ("renameat2", 3, 0, 0, 0),
        ("fsync", 3, 0, 0, 0),
        ("pwrite64", 5, 4096, 4096, 4096),
        ("fsync", 5, 0, 0, 0),
        ("pwrite64", 6, 16384, 4096, 2048),
        ("pwrite64", 6, second_offset, 2048, 2048),
        ("fsync", sync_fd, 0, 0, 0),
        ("close", 6, 0, 0, 0),
        ("unlinkat", 3, 0, 0, 0),
        ("fsync", 3, 0, 0, 0),
    ]
    trace = []
    for number, (operation, fd, offset, length, result) in enumerate(operations, 1):
        common = dict(event=number, operation=operation, fd=fd, offset=offset, length=length)
        trace.append(dict(common, edge="before", result=None, errno=None))
        trace.append(dict(common, edge="after", result=result, errno=0))
    return trace


class SqlCrashOracle(unittest.TestCase):
    def test_short_marker_write_finishes_only_on_the_final_transfer(self):
        marker_write, marker_sync = commit_boundary(mutation_trace())
        self.assertEqual(marker_sync, 11)
        self.assertEqual(cut_outcome((9, "after"), marker_write), "old")
        self.assertEqual(cut_outcome((10, "before"), marker_write), "old")
        self.assertEqual(cut_outcome((10, "after"), marker_write), "new")
        self.assertEqual(cut_outcome((marker_sync, "before"), marker_write), "new")
        self.assertEqual(cut_outcome((13, "after"), marker_write), "new")

    def test_gap_between_marker_writes_is_rejected(self):
        with self.assertRaisesRegex(CampaignError, "contiguous aligned frame"):
            commit_boundary(mutation_trace(second_offset=18433))

    def test_sync_on_main_file_is_not_a_commit_marker_sync(self):
        with self.assertRaisesRegex(CampaignError, "sync and close the committed journal"):
            commit_boundary(mutation_trace(sync_fd=5))

    def test_consistent_but_wrong_image_is_rejected_before_replay(self):
        images = {"old": b"stock=100; orders=0; movements=0", "new": b"stock=98; orders=1; movements=1"}
        with self.assertRaisesRegex(CampaignError, "expected new inventory image; recovered old"):
            inventory_outcome(images["old"], images, "new")
        with self.assertRaisesRegex(CampaignError, "expected old inventory image; recovered new"):
            inventory_outcome(images["new"], images, "old")
        with self.assertRaisesRegex(CampaignError, "recovered neither image"):
            inventory_outcome(b"stock=98; orders=0; movements=0", images, "new")

    def test_rejects_consistent_wrong_order_even_as_clean_baseline(self):
        images = crash_images()
        old, new = images["old"], images["new"]
        self.assertNotEqual(old, new)
        self.assertIn(b"\tI98\tI100\tI1250\tI1\t", new)
        self.assertIn(b"\tI-2\tX", new)
        self.assertIn(b"\tI2500\tN\tX00ff\n", new)
        with self.assertRaisesRegex(CampaignError, "recovered neither image"):
            inventory_outcome(new.replace(b"I2500", b"I3750"), images, "new")

    def test_power_cut_requires_new_only_after_marker_sync(self):
        write, sync = commit_boundary(mutation_trace())
        expected = {(write, "before"): ("old",), (write, "after"): ("old", "new"),
                    (sync, "before"): ("old", "new"), (sync, "after"): ("new",),
                    (sync + 1, "before"): ("new",)}
        for cut, outcomes in expected.items():
            with self.subTest(cut=cut):
                self.assertEqual(vm_inventory_outcomes(cut, write, sync), outcomes)

    def test_power_cut_uncertain_window_accepts_either_complete_image_not_a_mixture(self):
        images = crash_images()
        write, sync = commit_boundary(mutation_trace())
        outcomes = vm_inventory_outcomes((sync, "before"), write, sync)
        for name, image in images.items():
            self.assertEqual(inventory_outcome(image, images, *outcomes), name)
        mixed = images["new"].replace(b"\tI98\tI100\t", b"\tI100\tI100\t")
        with self.assertRaisesRegex(CampaignError, "recovered neither image"):
            inventory_outcome(mixed, images, *outcomes)


if __name__ == "__main__":
    unittest.main()
