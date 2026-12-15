#!/usr/bin/env python3
import pandas as pd
from pathlib import Path

# Access Snakemake object
input_files = snakemake.input.hits  # list of input TSVs
# reads per sample (quality-filtered count, the ECMSD input), keyed by sample
total_reads = {
    Path(f).name.removesuffix("_quality_filtered.count"): int(Path(f).read_text())
    for f in snakemake.input.counts
}
output_file = snakemake.output.hits  # reads per sample and taxon
status_file = snakemake.output.status  # call status per sample and taxon
taxonomic_hierarchy = (
    snakemake.params.taxonomic_hierarchy
)  # e.g., "genus", "family", etc.

all_dfs = []
taxonomic_column = taxonomic_hierarchy.lower()

for file in input_files:
    df = pd.read_csv(file, sep="\t")

    # no contamination hits for this sample -> keep it as a placeholder row
    # instead of dropping it. A zero-only row breaks MultiQC's relative-stacked
    # bargraph ("No datasets to plot") when it's the individual's only sample,
    # since relative stacking can't normalize a row that sums to zero
    # (ponytail: synthetic placeholder row, revisit if ECMSD output format changes)
    if df.empty:
        df = pd.DataFrame(
            {
                taxonomic_column: ["none_detected"],
                "TotalReads": [1],
                "status": ["-"],
            }
        )

    sample_name = Path(file).stem
    df["Sample"] = sample_name.replace(
        f"_Mito_summary_{taxonomic_hierarchy}_proportions", ""
    )

    # remove Proportion column if exists
    if "Proportion" in df.columns:
        df = df.drop(columns=["Proportion"])

    all_dfs.append(df)

# Combine all dataframes
combined = pd.concat(all_dfs, ignore_index=True)

# Pivot: rows = Sample, columns = Genus, values = TotalReads
matrix = combined.pivot_table(
    index="Sample",
    columns=taxonomic_hierarchy.lower(),
    values="TotalReads",
    fill_value=0,  # fill missing combinations with 0
)

# Sort columns by total reads (descending)
matrix = matrix[matrix.sum(axis=0).sort_values(ascending=False).index]

# Optional: reset column names if you want a flat TSV
matrix.reset_index(inplace=True)

# Save as TSV
matrix.to_csv(output_file, sep="\t", index=False)

# Call status (confident, ambiguous, poor_fit, low_evidence, mixed) per sample and taxon,
# same rows and columns as the read matrix; "-" where the sample has no reads of a taxon.
if "status" not in combined.columns:  # ECMSD < 1.4.0 writes no status
    combined["status"] = "-"
# ECMSD >= 1.4.0 also gives each taxon's share of ALL input reads; show it next to the status,
# since "proportion" is only the share of mito-assigned reads. NA/absent -> status alone.
if "FractionOfAllReads" in combined.columns:
    fraction = pd.to_numeric(combined["FractionOfAllReads"], errors="coerce")
    shown = (
        (fraction * 100).map("{:.3g} %".format)
        + " of "
        + combined["Sample"].map(total_reads).map("{:,}".format)
        + " reads"
    )
    combined["status"] = combined["status"].where(
        fraction.isna() | (combined["status"] == "-"),
        combined["status"] + " (" + shown + ")",
    )
status = combined.pivot_table(
    index="Sample", columns=taxonomic_column, values="status", aggfunc="first"
)
status = status.reindex(columns=matrix.columns.drop("Sample")).fillna("-")
status.reset_index().to_csv(status_file, sep="\t", index=False)
