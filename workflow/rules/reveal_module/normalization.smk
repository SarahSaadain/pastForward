####################################################
# Snakemake rules
####################################################


rule normalize_visualization_of_individual:
    input:
        coverage="{species}/results/reveal_module/{feature_library}/visualization/individual_level/{individual}_coverage.tsv.gz",
    output:
        normalized=temp(
            "{species}/results/reveal_module/{feature_library}/visualization/individual_level/{individual}_coverage.normalized.tsv"
        ),
        exclusion_reason="{species}/results/reveal_module/{feature_library}/visualization/individual_level/{individual}_coverage.normalized.exclusion_reason.txt",
        # raw SCG depth and depth class, for covstats --norm-report
        report="{species}/results/reveal_module/{feature_library}/visualization/individual_level/{individual}_coverage.normalized.report.tsv",
    log:
        "{species}/results/reveal_module/{feature_library}/visualization/individual_level/{individual}_coverage.normalized.log",
    conda:
        REVEAL_CONDA_ENV
    params:
        end_distance=lambda _: _setting(
            "reveal_module", "normalization", "settings", "end_distance", default=100
        ),
        exclude_quantile=lambda _: _setting(
            "reveal_module",
            "normalization",
            "settings",
            "exclude_quantile",
            default=25,
        ),
        skip_low_coverage=lambda _: _setting(
            "reveal_module",
            "normalization",
            "settings",
            "skip_low_coverage_individuals",
            default=True,
        ),
    message:
        "Normalizing REVEAL coverage for {wildcards.individual} of {wildcards.species}."
    shell:
        """
        set +e
        REVEAL normalize \
            --so "{input.coverage}" \
            --outfile "{output.normalized}" \
            --report "{output.report}" \
            --end-distance {params.end_distance} \
            --exclude-quantile {params.exclude_quantile} >"{log}" 2>&1
        rc=$?
        set -e

        if [ $rc -ne 0 ]; then
            # "Insufficient coverage": SCG factor 0. "Sample rejected": below REVEAL --min-depth (0.5x).
            if [ "{params.skip_low_coverage}" = "True" ] && grep -qE "Insufficient coverage to normalize|Sample rejected" "{log}"; then
                grep -E "Insufficient coverage to normalize|Sample rejected" "{log}" | tail -n 1 >"{output.exclusion_reason}"
                : >"{output.normalized}"
                # factor 0 exits before REVEAL writes the report
                [ -e "{output.report}" ] || printf 'scg_depth\\tn_scg\\tscg_zero_frac\\tdepth_class\\n' >"{output.report}"
            else
                exit $rc
            fi
        else
            : >"{output.exclusion_reason}"
        fi
        """


rule compress_visualization_coverage_normalized_of_individual:
    input:
        source="{species}/results/reveal_module/{feature_library}/visualization/individual_level/{individual}_coverage.normalized.tsv",
    output:
        target="{species}/results/reveal_module/{feature_library}/visualization/individual_level/{individual}_coverage.normalized.tsv.gz",
    log:
        "{species}/results/reveal_module/{feature_library}/visualization/individual_level/{individual}_coverage.normalized_compress.log",
    conda:
        "../../envs/pigz.yaml"
    threads: 4
    message:
        "Compressing REVEAL normalized output for {wildcards.individual} of {wildcards.species}"
    shell:
        'pigz -p {threads} -c "{input.source}" > "{output.target}" 2> "{log}"'
