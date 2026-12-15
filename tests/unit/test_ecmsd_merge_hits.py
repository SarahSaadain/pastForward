"""ecmsd_merge_hits_per_individual: read matrix and call status table from ECMSD >= 1.4.0
proportions files (weighted, fractional TotalReads and a status column).

Run: python -m unittest tests.unit.test_ecmsd_merge_hits
"""

import os
import runpy
import tempfile
import unittest
from types import SimpleNamespace

try:
    import pandas as pd
except ImportError:
    raise unittest.SkipTest("pandas not installed")

SCRIPT = os.path.join(
    os.path.dirname(__file__),
    "../../workflow/scripts/read_module/taxonomic_screening/"
    "check_taxonomic_screening_ecmsd_script_ecmsd_merge_hits_per_individual.py",
)
HEADER = "species\tTotalReads\tProportion\tstatus\n"


class TestEcmsdMergeHits(unittest.TestCase):
    def merge(self, files):
        tmp = tempfile.mkdtemp()
        inputs = []
        for sample, body in files.items():
            path = os.path.join(tmp, f"{sample}_Mito_summary_species_proportions.txt")
            with open(path, "w") as f:
                f.write(body)
            inputs.append(path)
            with open(os.path.join(tmp, f"{sample}_quality_filtered.count"), "w") as f:
                f.write("1000000")
        hits, status = os.path.join(tmp, "hits.tsv"), os.path.join(tmp, "status.tsv")
        sm = SimpleNamespace(
            input=SimpleNamespace(
                hits=inputs,
                counts=[
                    os.path.join(tmp, f"{sample}_quality_filtered.count")
                    for sample in files
                ],
            ),
            output=SimpleNamespace(hits=hits, status=status),
            params=SimpleNamespace(taxonomic_hierarchy="species"),
        )
        runpy.run_path(SCRIPT, init_globals={"snakemake": sm})
        read = lambda p: pd.read_csv(p, sep="\t", index_col="Sample")  # noqa: E731
        return read(hits), read(status)

    def test_status_follows_read_matrix(self):
        hits, status = self.merge(
            {
                "S1": HEADER
                + "Drosophila_melanogaster\t120.5\t0.8\tconfident\n"
                + "Drosophila_simulans\t30.25\t0.2\tpoor_fit\n",
                "S2": HEADER + "Homo_sapiens\t10\t1\tambiguous\n",
                "S3": HEADER,
            }
        )
        self.assertAlmostEqual(hits.loc["S1", "Drosophila_simulans"], 30.25)
        self.assertEqual(list(status.columns), list(hits.columns))
        self.assertEqual(status.loc["S1", "Drosophila_melanogaster"], "confident")
        self.assertEqual(status.loc["S1", "Drosophila_simulans"], "poor_fit")
        self.assertEqual(status.loc["S1", "Homo_sapiens"], "-")
        self.assertEqual(status.loc["S2", "Homo_sapiens"], "ambiguous")
        self.assertEqual(status.loc["S3", "none_detected"], "-")

    def test_fraction_of_all_reads_next_to_status(self):
        _, status = self.merge(
            {
                "S1": "species\tTotalReads\tProportion\tFractionOfAllReads\tstatus\n"
                + "Homo_sapiens\t10\t0.5\t0.000012\tconfident\n"
                + "Mus_musculus\t10\t0.5\tNA\tpoor_fit\n"
            }
        )
        self.assertEqual(
            status.loc["S1", "Homo_sapiens"], "confident (0.0012 % of 1,000,000 reads)"
        )
        self.assertEqual(status.loc["S1", "Mus_musculus"], "poor_fit")

    def test_old_ecmsd_without_status(self):
        _, status = self.merge(
            {"S1": "species\tTotalReads\tProportion\nHomo_sapiens\t5\t1\n"}
        )
        self.assertEqual(status.loc["S1", "Homo_sapiens"], "-")


if __name__ == "__main__":
    unittest.main(verbosity=2)
