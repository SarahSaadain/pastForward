import gzip
import os
import re
import subprocess
import sys
import tempfile
import unittest
from types import SimpleNamespace
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "workflow"))
from scripts.index_compression import (
    INDEX_REGEX,
    index_archives,
    mapper,
    restore_indexes,
    unpack_needed,
)

OLD = 1_000_000_000


class IndexCompressionTest(unittest.TestCase):
    def setUp(self):
        self.old_cwd = os.getcwd()
        self.tmp = tempfile.TemporaryDirectory()
        os.chdir(self.tmp.name)
        self.ref = Path("Sp/processed/reference_module/R/reference")
        self.ref.mkdir(parents=True)
        self.raw = self.ref / "R.fa.0123"
        self.gz = self.ref / "R.fa.0123.gz"
        self.gz.write_bytes(gzip.compress(b"x" * 1000))
        os.utime(self.gz, (OLD, OLD))
        (self.ref / "R.fa").write_text(">a\nAC\n")
        self.cfg = {"species": {"Sp": {}, "Off": {"execute": False}}}

    def tearDown(self):
        os.chdir(self.old_cwd)
        self.tmp.cleanup()

    def test_restore_makes_empty_placeholder_with_archive_mtime(self):
        restore_indexes(self.cfg)
        self.assertEqual(self.raw.stat().st_size, 0)
        self.assertEqual(int(self.raw.stat().st_mtime), OLD)
        self.assertTrue(self.gz.exists())

    def test_unpack_needed_only_for_indexes_a_job_reads(self):
        restore_indexes(self.cfg)
        unpack_needed(self.cfg, [SimpleNamespace(input=["Sp/other.txt"])])
        self.assertEqual(self.raw.stat().st_size, 0)  # no job reads it
        unpack_needed(self.cfg, [SimpleNamespace(input=["./" + str(self.raw)])])
        self.assertEqual(self.raw.read_bytes(), b"x" * 1000)
        self.assertEqual(int(self.raw.stat().st_mtime), OLD)

    def test_empty_archive_is_refused(self):
        self.gz.write_bytes(b"")
        with self.assertRaises(RuntimeError):
            restore_indexes(self.cfg)

    def test_archive_of_empty_index_is_refused_on_unpack(self):
        self.gz.write_bytes(gzip.compress(b""))
        restore_indexes(self.cfg)
        with self.assertRaises(RuntimeError):
            unpack_needed(self.cfg, [SimpleNamespace(input=[str(self.raw)])])

    def test_killed_run_placeholder_is_recreated_not_trusted(self):
        restore_indexes(self.cfg)
        restore_indexes(self.cfg)
        self.assertEqual(self.raw.stat().st_size, 0)

    def test_existing_raw_index_is_left_alone(self):
        self.raw.write_text("real")
        restore_indexes(self.cfg)
        self.assertEqual(self.raw.read_text(), "real")

    def _load_in_subprocess(self, after_restore=""):
        code = "\n".join(
            [
                "import os, sys",
                f"sys.path.insert(0, {str(Path(__file__).resolve().parents[2] / 'workflow')!r})",
                "from types import SimpleNamespace as N",
                "from scripts.index_compression import restore_indexes, unpack_needed",
                "cfg = {'species': {'Sp': {}}}",
                "restore_indexes(cfg)",
                after_restore,
                # with --directory, Snakemake is back in the start folder when atexit runs
                "os.chdir('/')",
            ]
        )
        subprocess.run([sys.executable, "-c", code], check=True)

    def test_load_without_jobs_keeps_index_of_a_live_run(self):
        # doctor or unlock next to a run: the run's unpacked index must survive their exit.
        self.raw.write_text("real")
        self._load_in_subprocess()
        self.assertEqual(self.raw.read_text(), "real")

    def test_load_without_jobs_removes_its_placeholders_at_exit(self):
        self._load_in_subprocess()
        self.assertFalse(self.raw.exists())
        self.assertTrue(self.gz.exists())

    def test_real_run_removes_unpacked_index_at_exit(self):
        lone = self.ref / "R.fa.amb"  # no archive: not ours to remove
        lone.write_text("x")
        self._load_in_subprocess("unpack_needed(cfg, [N(input=[%r])])" % str(self.raw))
        self.assertFalse(self.raw.exists())
        self.assertTrue(self.gz.exists())
        self.assertTrue(lone.exists())
        self.assertTrue((self.ref / "R.fa").exists())

    def test_job_subprocess_does_not_remove_indexes_at_exit(self):
        self.raw.write_text("real")
        code = (
            "import sys; sys.path.insert(0, %r); sys.argv = ['snakemake', '--target-jobs', 'r:x=1'];"
            "from scripts.index_compression import restore_indexes;"
            "restore_indexes({'species': {'Sp': {}}})"
        ) % str(Path(__file__).resolve().parents[2] / "workflow")
        subprocess.run([sys.executable, "-c", code], check=True)
        self.assertTrue(self.raw.exists())

    def test_archives_per_mapper(self):
        self.assertEqual(index_archives("a.fa", "minimap2"), ["a.fa.mmi.gz"])
        self.assertEqual(index_archives("a.fa", "minimap2", mmi="a.mmi"), ["a.mmi.gz"])
        self.assertIn("a.fa.sa.gz", index_archives("a.fa", "bwa-aln"))
        self.assertIn("a.fa.0123.gz", index_archives("a.fa", "bwa-mem2"))
        self.assertNotIn("a.fa.0123.gz", index_archives("a.fa", "bwa-mem3"))
        self.assertIn("a.fa.pac.gz", index_archives("a.fa", "bwa-mem3"))
        self.assertIn("a.fa.sa.gz", index_archives("a.fa", "bwa-mem"))
        self.assertEqual(
            index_archives("a.fa", "minibwa"), ["a.fa.l2b.gz", "a.fa.mbw.gz"]
        )
        self.assertIn("a.fa.rev.2.bt2.gz", index_archives("a.fa", "bowtie2"))
        self.assertIn("a.fa.4.ebwt.gz", index_archives("a.fa", "bowtie"))
        self.assertTrue(re.fullmatch(INDEX_REGEX + r"\.gz", "x/a.fa.rev.1.bt2.gz"))

    def test_mapper_lookup_and_fallback(self):
        cfg = {
            "pipeline": {
                "reveal_module": {"mapping": {"settings": {"mapper": "minimap2"}}}
            }
        }
        self.assertEqual(mapper({}, "reference_module"), "bwa-mem3")
        self.assertEqual(mapper(cfg, "reveal_module"), "minimap2")
        self.assertEqual(mapper(cfg, "reveal_module", "scg_selector"), "minimap2")


if __name__ == "__main__":
    unittest.main()
