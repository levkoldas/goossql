#!/usr/bin/env python3
"""The scheduler cannot publish timing from incomplete benchmark evidence."""
from copy import deepcopy
from dataclasses import replace
import unittest

from run import benchmark_pairs, check_record
from workloads import Case, corpus


class ResultEvidence(unittest.TestCase):
    def setUp(self):
        self.case = Case("count", "aggregate", "", 'SELECT COUNT(*) AS "Count" FROM t')
        self.expected = {"rows": 1, "checksum": "12" * 32}
        self.record = {
            "name": "count", "backend": "duckdb", "mode": "memory", "status": "ok",
            "repetitions_requested": 2, "rawsamples_ns": [2100, 2200], **self.expected,
            "verification_samples": [{**self.expected, "timed_rows": 1} for _ in range(2)],
        }

    def check(self, record):
        return check_record(record, self.case, "duckdb", "memory", 2, self.expected)

    def test_missing_or_extra_replay_cannot_publish_all_timings(self):
        for shape in (None, [], self.record["verification_samples"][:1], self.record["verification_samples"] * 2):
            with self.subTest(shape=shape), self.assertRaisesRegex(ValueError, "per-repetition verification"):
                self.check({**self.record, "verification_samples": shape})

    def test_each_timed_drain_and_replay_must_agree(self):
        for field, wrong in (("timed_rows", 0), ("rows", 2), ("checksum", "cd" * 32)):
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, "timed drain or replayed"):
                record = deepcopy(self.record)
                record["verification_samples"][1][field] = wrong
                self.check(record)

    def test_identical_wrong_replays_are_not_oracle_evidence(self):
        record = {**self.record, "checksum": "cd" * 32,
                  "verification_samples": [{"rows": 1, "timed_rows": 1, "checksum": "cd" * 32}] * 2}
        with self.assertRaisesRegex(ValueError, "independent oracle mismatch"):
            self.check(record)

    def test_limit_requires_a_replay_but_never_a_complete_checksum(self):
        case = replace(self.case, name="bounded", expected_error="work_limit")
        record = {**self.record, "name": case.name, "backend": "goose", "status": "expected_limit",
                  "rows": 0, "checksum": None,
                  "verification_samples": [{"rows": 0, "timed_rows": 0, "checksum": None}] * 2}
        check_record(record, case, "goose", "memory", 2, None)
        with self.assertRaisesRegex(ValueError, "per-repetition verification"):
            check_record({**record, "verification_samples": []}, case, "goose", "memory", 2, None)
        with self.assertRaisesRegex(ValueError, "must not report a complete result checksum"):
            check_record({**record, "checksum": self.expected["checksum"]}, case, "goose", "memory", 2, None)


class BenchmarkScope(unittest.TestCase):
    def test_static_scope_does_not_hide_native_goose_prerequisites(self):
        data = {"tables": {name: {"rows": 180} for name in ("orders", "customers", "stock_movements")}}
        names = {"operations.backup", "operations.recover_prepared", "point.date_decimal", "embedding.callback", "aggregate.count"}
        cases = [case for case in corpus(data, 1) if case.name in names]
        jobs, excluded = benchmark_pairs(cases, ("goose", "sqlite", "duckdb", "h2"), ("memory", "native"))
        present = {(case.name, backend, mode) for case, backend, mode in jobs}
        self.assertEqual({(backend, mode) for name, backend, mode in present if name == "operations.backup"},
                         {("goose", "native"), ("sqlite", "native")})
        self.assertEqual({(backend, mode) for name, backend, mode in present if name == "operations.recover_prepared"},
                         {("goose", "native")})
        self.assertNotIn(("point.date_decimal", "sqlite", "native"), present)
        self.assertIn(("point.date_decimal", "h2", "memory"), present)
        self.assertIn(("embedding.callback", "goose", "memory"), present)
        self.assertNotIn(("embedding.callback", "h2", "native"), present)
        self.assertIn(("aggregate.count", "duckdb", "memory"), present)
        refused = {(row["name"], row["backend"], row["mode"]) for row in excluded if row["reason"]}
        self.assertEqual(len(present | refused), len(names) * 8)
        self.assertFalse(present & refused)


if __name__ == "__main__":
    unittest.main()
