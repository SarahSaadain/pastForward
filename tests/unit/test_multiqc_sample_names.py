#!/usr/bin/env python3
"""
Unit tests for the MultiQC sample-name pattern in
    workflow/scripts/summary_module/create_multiqc_species_individual_script_create_multiqc_species_individual_config.py

Reports spanning several references must keep the reference in the sample name, or MultiQC
overwrites one reference's QualiMap/samtools results with another's. Run with:
    python3 tests/unit/test_multiqc_sample_names.py
"""

import os
import re
import sys
import unittest

import yaml

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
sys.path.insert(0, os.path.join(REPO_ROOT, "workflow"))

from scripts.summary_module.create_multiqc_species_individual_script_create_multiqc_species_individual_config import (  # noqa: E402
    generate_multiqc_config_for_species_and_individual,
    sample_name_pattern,
)

REFS = ["GCF_000001215_4_Release_6_plus_ISO1_MT_genomic", "wMel_AE017196_1"]


def keep(pattern, name):
    """What MultiQC's regex_keep leaves of a file name."""
    return re.search(pattern, name).group(0)


class SampleNamePatternTest(unittest.TestCase):
    def test_one_reference_keeps_individual_only(self):
        p = sample_name_pattern(["wMel_AE017196_1"])
        self.assertEqual(keep(p, "Dmel1959_wMel_AE017196_1.txt"), "Dmel1959")

    def test_several_references_keep_reference(self):
        p = sample_name_pattern(REFS)
        self.assertEqual(
            keep(p, "Dmel1959_wMel_AE017196_1.c_curve.txt"), "Dmel1959_wMel_AE017196_1"
        )
        self.assertEqual(
            keep(p, f"Dmel2018_{REFS[0]}_final.bam"), f"Dmel2018_{REFS[0]}"
        )
        # read-module files carry no reference: one row per individual, as before
        self.assertEqual(keep(p, "Dmel2018_merged_fastqc.zip"), "Dmel2018")

    def test_prefix_reference_does_not_cut_longer_one(self):
        p = sample_name_pattern(["ref", "ref_long"])
        self.assertEqual(keep(p, "Ind1_ref_long_stats.txt"), "Ind1_ref_long")

    def test_config_yaml_parses_with_pattern(self):
        cfg = yaml.safe_load(
            generate_multiqc_config_for_species_and_individual(
                "Dmel", "overall", "logo.png", REFS
            )
        )
        self.assertEqual(
            cfg["extra_fn_clean_exts"][0]["pattern"], sample_name_pattern(REFS)
        )


if __name__ == "__main__":
    unittest.main()
