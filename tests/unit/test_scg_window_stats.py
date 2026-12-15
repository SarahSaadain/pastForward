#!/usr/bin/env python3
"""
Unit tests for the window median and spike fraction of the SCG stats step
(workflow/scripts/reveal_module/scg/compute_scg_stats_for_bam.py). Needs numpy only.
    python3 tests/unit/test_scg_window_stats.py
"""

import os
import sys
import unittest

import numpy as np

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(REPO_ROOT, "workflow"))

from scripts.reveal_module.scg.compute_scg_stats_for_bam import (  # noqa: E402
    add_window_stats,
    window_means,
)


class TestWindowMeans(unittest.TestCase):
    def test_short_remainder_is_dropped(self):
        self.assertEqual(len(window_means(np.ones(600))), 2)

    def test_half_window_remainder_is_kept(self):
        self.assertEqual(len(window_means(np.ones(625))), 3)

    def test_one_window_or_less_gives_plain_mean(self):
        self.assertEqual(list(window_means(np.array([1.0, 3.0]))), [2.0])
        self.assertEqual(len(window_means(np.ones(250))), 1)


class TestSpikeFrac(unittest.TestCase):
    def test_spiked_windows_counted_against_global_baseline(self):
        # baseline = median of window medians = 10, threshold = 3 * 10 + 5 = 35
        flat = {f"g{i}": np.full(1000, 10.0) for i in range(3)}
        spiky = np.full(1000, 10.0)
        spiky[:250] = 100.0  # 1 of 4 windows
        depths = dict(flat, spiky=spiky)
        stats = {c: {} for c in depths}
        add_window_stats(stats, depths)
        self.assertEqual(stats["spiky"]["spike_threshold"], 35.0)
        self.assertEqual(stats["spiky"]["spike_frac"], 0.25)
        self.assertEqual(stats["g0"]["spike_frac"], 0.0)
        self.assertEqual(stats["spiky"]["window_median_depth"], 10.0)


if __name__ == "__main__":
    unittest.main()
