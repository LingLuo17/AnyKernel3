from collections import Counter
from random import Random
import unittest
from unittest.mock import patch

from scripts.sample_build_matrix import sample_builds


class SampleBuildTests(unittest.TestCase):
    def test_two_distinct_builds_per_android_and_kernel(self):
        rows = sample_builds({"build_all": True}, Random(1))
        counts = Counter((r["android_version"], r["kernel_version"]) for r in rows)
        self.assertEqual(len(counts), 8)
        self.assertEqual(set(counts.values()), {2})
        targets = {(r["android_version"], r["kernel_version"],
                    r.get("display_sub") or r["sub_level"]) for r in rows}
        self.assertEqual(len(targets), len(rows))

    def test_selected_group_only(self):
        inputs = {"build_all": False, "build_a12_5_10": True}
        rng = Random(2)
        pairs = set()
        for _ in range(6):
            rows = sample_builds(inputs, rng)
            self.assertEqual(len(rows), 2)
            for row in rows:
                self.assertEqual((row["android_version"], row["kernel_version"]),
                                 ("android12", "5.10"))
                self.assertIn("revision", row)
            pairs.add(frozenset(r["sub_level"] for r in rows))
        self.assertGreater(len(pairs), 1)

    def test_duplicate_sublevels_and_lts(self):
        rows = [{"sub_level": "20", "os_patch_level": date}
                for date in ("2026-04", "2026-05")]
        job = {"with": {"android_version": "android17", "kernel_version": "6.18"},
               "strategy": {"matrix": {"include": rows}}}
        inputs = {"build_a17_6_18": True}
        with patch("scripts.sample_build_matrix.yaml.safe_load",
                   return_value={"jobs": {"build-kernels-a17-6-18": job}}):
            with self.assertRaises(ValueError):
                sample_builds(inputs)
            rows.append({"sub_level": "X", "display_sub": "70", "os_patch_level": "lts"})
            self.assertEqual({r["sub_level"] for r in sample_builds(inputs)}, {"20", "X"})

    def test_empty_selection(self):
        with self.assertRaises(ValueError):
            sample_builds({"build_all": False})
