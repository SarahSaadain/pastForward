import numpy as np
import logging
import sys
import json

logger = logging.getLogger(__name__)

# Same window rules and spike threshold as REVEAL (window_means, GCModel.fit).
WINDOW = 250
SPIKE_FACTOR = 3.0
SPIKE_OFFSET = 5.0


def window_means(depths: np.ndarray, window: int = WINDOW) -> np.ndarray:
    """Means of consecutive windows. A last window under half size is dropped,
    a sequence of at most one window gives its plain mean."""
    if len(depths) <= window:
        return np.array([depths.mean()])
    nfull = len(depths) // window
    means = list(depths[: nfull * window].reshape(nfull, window).mean(axis=1))
    if len(depths) - nfull * window >= window / 2:
        means.append(depths[nfull * window :].mean())
    return np.asarray(means)


def add_window_stats(stats: dict, depths_by_contig: dict) -> None:
    """Add window_median_depth, spike_threshold and spike_frac to stats, in place.

    spike_frac = share of windows above SPIKE_FACTOR * baseline + SPIKE_OFFSET,
    where baseline is the median over all contigs of their window median. The
    baseline is global per sample (as in REVEAL), not per gene: a gene that is
    mostly spike would otherwise raise its own threshold and look clean.
    """
    windows = {c: window_means(d) for c, d in depths_by_contig.items()}
    medians = {c: float(np.median(w)) for c, w in windows.items()}
    baseline = float(np.median(list(medians.values()))) if medians else 0.0
    threshold = SPIKE_FACTOR * baseline + SPIKE_OFFSET
    for contig, w in windows.items():
        stats[contig]["window_median_depth"] = medians[contig]
        stats[contig]["spike_threshold"] = threshold
        stats[contig]["spike_frac"] = float(np.mean(w > threshold))


def stats_from_array(depths: np.ndarray, length: int, contig: str) -> dict:
    if len(depths) != length:
        logger.warning(
            f"Contig {contig}: expected {length} positions, got {len(depths)}"
        )

    return {
        "min_depth": int(depths.min()),
        "avg_depth": float(depths.mean()),
        "median_depth": float(np.median(depths)),
        "max_depth": int(depths.max()),
        "length": length,
        "covered_bases": int(np.count_nonzero(depths)),
        "breadth": float(np.count_nonzero(depths) / length),
    }


def compute_all_contig_stats(bam_path: str) -> dict:
    """Compute coverage stats for every contig in the BAM using count_coverage()."""
    import pysam  # imported here so the helpers above load without pysam

    scg_stats = {}
    depths_by_contig = {}

    with pysam.AlignmentFile(bam_path, "rb") as bam:
        contig_lengths = dict(zip(bam.references, bam.lengths))
        contig_count = len(contig_lengths)
        logger.info(f"Processing {contig_count} contigs")

        for i, (contig, length) in enumerate(contig_lengths.items(), start=1):
            logger.info(f"[{i}/{contig_count}] Processing contig {contig}")

            if length == 0:
                logger.warning(
                    f"[{i}/{contig_count}] Contig {contig} has length 0, skipping"
                )
                scg_stats[contig] = {
                    "min_depth": 0,
                    "avg_depth": 0.0,
                    "median_depth": 0.0,
                    "max_depth": 0,
                    "length": 0,
                    "covered_bases": 0,
                    "breadth": 0.0,
                    "window_median_depth": 0.0,
                    "spike_threshold": 0.0,
                    "spike_frac": 0.0,
                }
                continue

            # quality_threshold=0 disables base quality filtering, consistent with samtools depth -q 0
            a, c, g, t = bam.count_coverage(
                contig, start=0, stop=length, quality_threshold=0, read_callback="all"
            )
            depths = np.array(a) + np.array(c) + np.array(g) + np.array(t)
            depths_by_contig[contig] = depths
            scg_stats[contig] = stats_from_array(depths, length, contig)
            logger.info(
                f"[{i}/{contig_count}] {contig}: "
                f"min={scg_stats[contig]['min_depth']}, "
                f"avg={scg_stats[contig]['avg_depth']:.2f}, "
                f"median={scg_stats[contig]['median_depth']:.2f}, "
                f"max={scg_stats[contig]['max_depth']}, "
                f"breadth={scg_stats[contig]['breadth']:.4f}"
            )

    add_window_stats(scg_stats, depths_by_contig)
    return scg_stats


if __name__ == "__main__":
    bam_file = snakemake.input.bam
    log_filename = snakemake.log[0]
    stats_file = snakemake.output.stats

    logging.basicConfig(
        level=logging.INFO,
        format="[%(asctime)s] [%(levelname)s] %(message)s",
        handlers=[logging.StreamHandler(sys.stderr), logging.FileHandler(log_filename)],
    )

    logger.info(f"Processing BAM: {bam_file}")
    scg_stats = compute_all_contig_stats(bam_file)

    with open(stats_file, "w") as f:
        json.dump(scg_stats, f, indent=2)

    logger.info(f"SCG stats for {bam_file} saved to {stats_file}")
