import pandas as pd

pd.concat(
    [
        pd.read_csv(
            f,
            header=None,
            names=[
                "reads_file",
                "individual",
                "raw_count",
                "adapter_removed_count",
                "quality_filtered_count",
            ],
        )
        for f in snakemake.input
    ],
    ignore_index=True,
).to_csv(snakemake.output.counts, index=False)
