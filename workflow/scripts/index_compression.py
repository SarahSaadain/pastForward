"""Mapping indexes live as temp() files; the pack_index rule keeps a .gz of each.

At workflow load an empty placeholder with the archive's mtime stands in for the .gz; a real run
unpacks it in onstart: when a planned job reads it. The index then looks untouched, so Snakemake neither
rebuilds it nor remaps finished individuals. A rule cannot do this: any job that produces the
index in the plan flags every mapping job as "input updated by another job".
"""

import atexit
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

# bwa-aln and bwa-mem (.bwt .sa), bwa-mem2 (.0123 .bwt.2bit.64), minibwa (.l2b .mbw), bowtie (.ebwt), bowtie2 (.bt2) and minimap2 (.mmi) index files.
# Also the wildcard_constraint of the pack_index rule.
INDEX_REGEX = r".+(?:\.(?:fa|fasta)\.(?:0123|amb|ann|bwt\.2bit\.64|bwt|pac|sa|l2b|mbw|(?:rev\.)?[1-4]\.(?:ebwt|bt2))|\.mmi)"
_INDEX = re.compile(INDEX_REGEX + r"\.gz$")

_SUFFIXES = {
    "bwa-aln": (".amb", ".ann", ".bwt", ".pac", ".sa"),
    "bwa-mem": (".amb", ".ann", ".bwt", ".pac", ".sa"),
    "bwa-mem2": (".0123", ".amb", ".ann", ".bwt.2bit.64", ".pac"),
    "bwa-mem3": (".amb", ".ann", ".bwt.2bit.64", ".pac"),
    "minibwa": (".l2b", ".mbw"),
    "bowtie": tuple(f".{n}.ebwt" for n in ("1", "2", "3", "4", "rev.1", "rev.2")),
    "bowtie2": tuple(f".{n}.bt2" for n in ("1", "2", "3", "4", "rev.1", "rev.2")),
}

# Folders that hold mapping indexes: reference, SCG library, feature library.
_GLOBS = (
    "processed/reference_module/*/reference/*.gz",
    "processed/reveal_module/scg/*.gz",
    "processed/reveal_module/*/library/*.gz",
)


def index_archives(fasta: str, mapper: str, mmi: str = None) -> list:
    """The .gz archives to request for the index of `fasta` (minimap2: `mmi`, default fasta + .mmi)."""
    if mapper == "minimap2":
        return [(mmi or fasta + ".mmi") + ".gz"]
    return [fasta + s + ".gz" for s in _SUFFIXES.get(mapper, _SUFFIXES["bwa-mem2"])]


def mapper(config: dict, module: str, step: str = "mapping") -> str:
    """Configured mapper of a step; the SCG selector falls back to the mapping step's mapper."""
    mod = (config.get("pipeline") or {}).get(module) or {}
    own = ((mod.get(step) or {}).get("settings") or {}).get("mapper")
    if own or step == "mapping":
        return own or "bwa-mem3"
    return mapper(config, module)


def _archives(config: dict):
    for species, sp_cfg in (config.get("species", {}) or {}).items():
        if (sp_cfg or {}).get("execute", True):
            for g in _GLOBS:
                for gz in sorted(Path(species).glob(g)):
                    if _INDEX.match(gz.name) and gz.is_file():
                        yield gz


def _remove(paths) -> None:
    for p in paths:
        p.unlink(missing_ok=True)


def _unpack(gz: Path) -> None:
    # -k keeps the .gz; gzip/pigz restore the mtime stored in the archive.
    subprocess.run(
        [shutil.which("pigz") or "gzip", "-d", "-k", "-f", str(gz)], check=True
    )


def restore_indexes(config: dict) -> None:
    """Stand in for every index that only exists as .gz with an empty placeholder (archive mtime).

    Planning sees the same files as before, but nothing is unpacked: unpack_needed() does that
    in onstart:, only when a planned job reads an index.

    A job subprocess (--target-jobs, e.g. on a Slurm node) loads the Snakefile too. It must not
    touch indexes: its exit would delete the raw indexes that other jobs of the run still need.
    """
    if "--target-jobs" in sys.argv:
        return
    placeholders = []
    for gz in _archives(config):
        if gz.stat().st_size == 0:
            raise RuntimeError(
                f"Index archive {gz} is empty (a killed pack_index?). Delete it and rerun."
            )
        raw = gz.with_suffix("")
        # An empty raw file is a placeholder left by a killed run.
        if raw.exists() and raw.stat().st_size > 0:
            continue
        mtime = gz.stat().st_mtime
        raw.touch()
        os.utime(raw, (mtime, mtime))
        placeholders.append(raw.absolute())
    # Only our own placeholders: a load that runs no jobs (dry run, doctor, unlock) must not
    # delete indexes a live run of this project unpacked. unpack_needed() cleans up after real runs.
    # Absolute paths: with --directory, Snakemake is back in the start folder when atexit runs.
    atexit.register(_remove, placeholders)


def unpack_needed(config: dict, jobs) -> None:
    """Replace placeholders by real indexes when a planned job lists them as input.

    Called from onstart:, so only a real run removes the unpacked indexes at its exit.
    """
    archives = list(_archives(config))
    # At exit, drop the raw index of every archive (jobs that needed them are done). onsuccess:
    # does not fire for a run with nothing to do, process exit always does.
    atexit.register(_remove, [gz.with_suffix("").absolute() for gz in archives])
    needed = {os.path.normpath(f) for job in jobs for f in job.input}
    for gz in archives:
        raw = gz.with_suffix("")
        if os.path.normpath(raw) in needed and raw.stat().st_size == 0:
            _unpack(gz)
            if raw.stat().st_size == 0:
                raise RuntimeError(
                    f"Unpacking {gz} gave an empty index. Delete it and rerun."
                )
