####################################################
# Module-level settings for rules
####################################################

_comp_execute = _setting(
    "reveal_module", "mapping", "settings", "competitive_mapping", default=False
)
_bam2so_mapqth = _setting(
    "reveal_module",
    "sequence_overview",
    "settings",
    "mapping_quality_threshold",
    default=5,
)

_SCG_CANDIDATES = "{species}/processed/reveal_module/scg/{species}_scg_library.fasta"
_GC_MODEL = "{species}/processed/reveal_module/scg/gc_model/{individual}_gcmodel.tsv"

####################################################
# Snakemake rules
####################################################


# Built once here: pysam would otherwise write it from every parallel fit_gc_model job.
rule index_scg_candidates_with_samtools:
    input:
        _SCG_CANDIDATES,
    output:
        f"{_SCG_CANDIDATES}.fai",
    log:
        f"{_SCG_CANDIDATES}.fai.log",
    params:
        extra="",
    wrapper:
        f"{WRAPPER_VERSION}/bio/samtools/faidx"


# GC bias curve of one sample, fitted on the reads of all BUSCO SCG candidates (wider GC range
# than the top SCGs). bam2so applies it with --gc-model-in. The candidate BAM may stay temp:
# Snakemake removes it only after this rule has read it. An individual with no usable reads on
# the candidates (blank, failed library) gets an empty model, so bam2so runs it uncorrected and
# skip_low_coverage_individuals can still exclude it, instead of failing the species comparison.
rule fit_gc_model:
    input:
        bam="{species}/processed/reveal_module/scg/reads_mapped/{individual}_scg_library.sorted.bam",
        bai="{species}/processed/reveal_module/scg/reads_mapped/{individual}_scg_library.sorted.bam.bai",
        fasta=_SCG_CANDIDATES,
        fai=f"{_SCG_CANDIDATES}.fai",
    output:
        model=_GC_MODEL,
        bed=temp(
            "{species}/processed/reveal_module/scg/gc_model/{individual}_candidates.bed"
        ),
    log:
        "{species}/processed/reveal_module/scg/gc_model/{individual}_gcmodel.log",
    conda:
        REVEAL_CONDA_ENV
    params:
        mapqth=_bam2so_mapqth,
    message:
        "Fitting the GC model for {wildcards.individual} of {wildcards.species}"
    shell:
        """
        awk -v OFS='\t' '{{print $1, 0, $2}}' "{input.fai}" >"{output.bed}"
        if ! REVEAL gcmodel \
            --infile "{input.bam}" \
            --fasta "{input.fasta}" \
            --bed "{output.bed}" \
            --mapqth {params.mapqth} \
            --outfile "{output.model}" >"{log}" 2>&1; then
            grep -q "no usable reads" "{log}" || exit 1
            : >"{output.model}"
            echo "No usable reads on the SCG candidates: empty model, bam2so runs uncorrected." >>"{log}"
        fi
        """


rule determine_visualization_of_individual_bam_to_so:
    input:
        bam="{species}/processed/reveal_module/{feature_library}/mapped/{individual}_{feature_library}_and_scg.sorted.bam",
        fasta=lambda wildcards: (
            f"{wildcards.species}/processed/reveal_module/{wildcards.feature_library}/library/{wildcards.feature_library}_and_scg.no_comp.suffixed.fasta"
            if _comp_execute
            else f"{wildcards.species}/processed/reveal_module/{wildcards.feature_library}/library/{wildcards.feature_library}_and_scg.suffixed.fasta"
        ),
        # fitted model; none (warned at startup) or empty (no usable reads): run uncorrected
        gc_model=lambda wildcards: (
            get_gc_model_for_individual(wildcards.species, wildcards.individual) or []
        ),
    output:
        coverage=temp(
            "{species}/results/reveal_module/{feature_library}/visualization/individual_level/{individual}_coverage.tsv"
        ),
    log:
        "{species}/results/reveal_module/{feature_library}/visualization/individual_level/{individual}_bam2so.log",
    conda:
        REVEAL_CONDA_ENV
    params:
        mapqth=_bam2so_mapqth,
        mc_snp=lambda _: _setting(
            "reveal_module",
            "sequence_overview",
            "settings",
            "minimum_count_snp",
            default=5,
        ),
        mf_snp=lambda _: _setting(
            "reveal_module",
            "sequence_overview",
            "settings",
            "minimum_frequency_snp",
            default=0.1,
        ),
        mc_indel=lambda _: _setting(
            "reveal_module",
            "sequence_overview",
            "settings",
            "minimum_count_indel",
            default=3,
        ),
        mf_indel=lambda _: _setting(
            "reveal_module",
            "sequence_overview",
            "settings",
            "minimum_frequency_indel",
            default=0.01,
        ),
    message:
        "Determining REVEAL coverage for {wildcards.individual} of {wildcards.species} using bam2so."
    shell:
        """
        gc_model="{input.gc_model}"
        [ -s "$gc_model" ] || gc_model=""
        REVEAL bam2so \
            --infile "{input.bam}" \
            --fasta "{input.fasta}" \
            --outfile "{output.coverage}" \
            --mapqth {params.mapqth} \
            --mc-snp {params.mc_snp} \
            --mf-snp {params.mf_snp} \
            --mc-indel {params.mc_indel} \
            --mf-indel {params.mf_indel} \
            ${{gc_model:+--gc-model-in "$gc_model"}} \
            2>"{log}"
        """


rule compress_visualization_coverage_of_individual:
    input:
        source="{species}/results/reveal_module/{feature_library}/visualization/individual_level/{individual}_coverage.tsv",
    output:
        target="{species}/results/reveal_module/{feature_library}/visualization/individual_level/{individual}_coverage.tsv.gz",
    log:
        "{species}/results/reveal_module/{feature_library}/visualization/individual_level/{individual}_coverage_compress.log",
    conda:
        "../../envs/pigz.yaml"
    threads: 4
    message:
        "Compressing REVEAL coverage output for {wildcards.individual} of {wildcards.species}"
    shell:
        'pigz -p {threads} -c "{input.source}" > "{output.target}" 2> "{log}"'
