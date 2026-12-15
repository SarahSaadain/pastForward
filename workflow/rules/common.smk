####################################################
# Common Python helper functions for rules
####################################################
# Helper functions used by more than one caller, or too involved to express
# as an inline lambda, are collected here (per `snakemake --lint`'s "mixed
# rules and functions" guidance) so their originating rule files stay
# rules-only. Small one-off helpers stay inline as lambdas at their call site.

import functools
import glob
import os

# Version of the Snakemake wrapper repository every `wrapper:` directive is pinned to. Bump it
# here, in one place, so all wrappers move together. A bump changes tool versions and rebuilds
# the wrapper envs, so treat it as its own release and check a dry run afterwards.
WRAPPER_VERSION = "v9.3.0"


def _setting(*keys, default=None):
    """config["pipeline"][keys[0]]...[keys[-1]], or default when the last key is missing.

    A missing or empty section on the way counts as missing. The last value is returned
    as is, so an explicit 0, "" or false in the config wins over the default.
    """
    node = config.get("pipeline") or {}
    for key in keys[:-1]:
        node = node.get(key) or {}
    return node.get(keys[-1], default)


def _mapper_default_extra(mapper):
    """Default extra flags for a mapper, used when the config sets none."""
    if mapper == "bwa-aln":
        return "-n 0.01 -k 2 -l 1024 -o 2"  # Oliva et al. 2021 (10.1093/bib/bbab076)
    if mapper == "minimap2":
        return "-ax sr"
    return ""


def _mapper_extra(settings, mapper):
    """Configured extra flags for a mapper. Missing or empty ("") falls back to the default."""
    # `or`, not a .get() default: "" would drop minimap2's -ax sr and make it write PAF.
    return (settings.get("mapper_extra_params") or "").strip() or _mapper_default_extra(
        mapper
    )


def _split_threads(cores, n_jobs, target=8, fallback=10):
    """Threads per job so that n_jobs parallel jobs fill `cores` evenly.

    Aims for about `target` threads per job, where the mapper's speedup flattens.
    Fewer jobs than slots: each job gets more threads (1 job on 16 cores: 16).
    More jobs: split evenly (16 cores: 2 x 8, 12 cores: 2 x 6).
    `fallback` is used when the core count is unknown (cluster runs without --cores).
    """
    if not cores:
        return fallback
    parallel = max(1, min(n_jobs, round(cores / target)))
    return max(1, cores // parallel)


@functools.cache
def _reference_mapping_job_count():
    """Individual x reference pairs without a _final.bam, i.e. still to map.

    A rerun with one individual left gives that one all cores. A _final.bam that
    exists but is out of date counts as done, so such reruns get too many threads
    each and run one after the other (slower, not wrong).
    """
    count = 0
    for species in config.get("species", {}):
        try:
            references = get_references_ids_for_species(species)
        except Exception:
            # No reference: the expected output manager skips this species too.
            continue
        for reference in references:
            for individual in get_individuals_for_species(species):
                count += not os.path.exists(
                    f"{species}/results/reference_module/{reference}/mapped/{individual}_{reference}_final.bam"
                )
    return count


# Threads per job where each mapper's speedup flattens. bwa-mem family: bwa-mem3 docs run
# 14-16 per instance. minimap2/bowtie2 throughput is flat from 12 to 48 threads (BWA-MEME,
# Bioinformatics 2022). bwa-aln: 7.4x at 8, 9.8x at 16 (BigBWA); not measured here.
_MAPPER_THREAD_TARGET = {
    "bwa-mem": 16,
    "bwa-mem2": 16,
    "bwa-mem3": 16,
    "minibwa": 16,
    "minimap2": 8,
    "bowtie": 8,
    "bowtie2": 8,
    "bwa-aln": 8,
}


def _reference_mapping_threads(wildcards):
    """Threads for the reference mapping rules: --cores split across mapping jobs."""
    # workflow.cores raises when no --cores is given (cluster runs); this is None then.
    return _split_threads(
        workflow.global_resources["_cores"].value,
        _reference_mapping_job_count(),
        target=_MAPPER_THREAD_TARGET.get(
            _ref_mapper, 8
        ),  # set in map_reads_to_reference.smk
    )


def _hardlink_or_copy(src, dst, hardlink):
    """Shell command that puts src at dst. A hard link (a copy across disks) only when src is
    temp(): Snakemake touches every output after its job, and a hard-linked output shares that
    touch with src. A src that stays on disk would then look newer than everything made from
    it, so every later run would rerun those jobs. Otherwise a copy (free with reflink on
    btrfs/xfs)."""
    if hardlink:
        return f'ln -fL "{src}" "{dst}" 2>/dev/null || cp "{src}" "{dst}"'
    return f'cp --reflink=auto "{src}" "{dst}" 2>/dev/null || cp "{src}" "{dst}"'


def _scg_mapper_and_extra(scg_settings, mapping_settings):
    """Mapper and extra flags for SCG mapping. Unset values come from the mapping step."""
    mapping_mapper = mapping_settings.get("mapper", "bwa-mem3")
    mapper = scg_settings.get("mapper") or mapping_mapper
    # Borrow the mapping step's flags only when both steps use the same mapper.
    # Flags for one mapper break another (bwa-aln flags handed to minimap2).
    extra = (scg_settings.get("mapper_extra_params") or "").strip() or (
        _mapper_extra(mapping_settings, mapper)
        if mapper == mapping_mapper
        else _mapper_default_extra(mapper)
    )
    return mapper, extra


def _dedup_enabled():
    """True unless pipeline.reference_module.deduplication.execute is false."""
    return _setting("reference_module", "deduplication", "execute", default=True)


def _merge_overlap_flag():
    n = _setting(
        "read_module", "adapter_removal", "settings", "merge_min_overlap", default=10
    )
    return f"--overlap_len_require {n} "


def _fastp_adapter_flags(paired):
    # Only set adapters get a flag. `adapters_sequences:` left empty in YAML is None, not {}.
    seqs = (
        _setting("read_module", "adapter_removal", "settings", "adapters_sequences")
        or {}
    )
    flags = [("--adapter_sequence", "r1")]
    if paired:
        flags.append(("--adapter_sequence_r2", "r2"))
    return " ".join(f"{flag} {seqs[key]}" for flag, key in flags if seqs.get(key))


def determine_reads_trimmed_final_input(wildcards):

    species = wildcards.species
    sample = wildcards.sample

    adapter_removal_active = _setting(
        "read_module", "adapter_removal", "execute", default=True
    )
    reads = get_raw_reads_for_sample(species, sample)
    if adapter_removal_active:
        if len(reads) == 2:
            # Paired-end: use the merged reads from fastp_pe
            return f"{species}/processed/read_module/reads_trimmed/{sample}_trimmed.pe.merged.fastq.gz"
        else:
            # Single-end: use the trimmed reads from fastp_se
            return f"{species}/processed/read_module/reads_trimmed/{sample}_trimmed.se.fastq.gz"
    else:
        # Adapter removal inactive: pass raw reads through directly (SE: 1 file, PE: 2 files)
        return reads


def fastp_jsons_for_species(species):
    # The fastp JSON is kept (not temp), so reading it never reruns adapter removal.
    # Empty when adapter removal is skipped, since then no report exists.
    if not _setting("read_module", "adapter_removal", "execute", default=True):
        return []
    reports = []
    for sample in get_sample_ids_for_species(species):
        layout = "pe" if len(get_raw_reads_for_sample(species, sample)) == 2 else "se"
        reports.append(
            f"{species}/results/read_module/reads_trimmed/fastp_report/{sample}_trimmed.{layout}.json"
        )
    return reports


def merge_reads_by_individual_input(wildcards):

    species = wildcards.species
    individual = wildcards.individual

    samples_of_individual = get_samples_for_species_individual(species, individual)

    if len(samples_of_individual) == 0:
        logger.info(f"Requested individual: {individual}")
        logger.error(
            f"No raw read files found for individual {individual}. Check that the individual ID is correct and that raw read files are present."
        )
        raise Exception(
            f"No raw read files found for individual {individual}. Check that the individual ID is correct and that raw read files are present."
        )

    # for each raw R1 file, generate the corresponding quality-filtered filename
    quality_filtered_files = []
    for sample in samples_of_individual:
        qf_file = f"{species}/processed/read_module/reads_quality_filtered/{sample}_quality_filtered_final.fastq.gz"
        quality_filtered_files.append(qf_file)

    # With keep_reads, a single sample is hard linked from its results/ copy, not from the kept
    # processed/ file: only this rule reads that copy, so the touch a hard link shares (see
    # _hardlink_or_copy) reaches nothing else, and the reads are not stored a third time.
    if _KEEP_READS and len(quality_filtered_files) == 1:
        return [
            f"{species}/results/read_module/reads_final/{samples_of_individual[0]}_final.fastq.gz"
        ]
    return quality_filtered_files


def get_snp_divergence_methods(analysis_settings):
    """
    The SNP divergence methods to run, from analysis.settings.snp_divergence_method.

    "both" runs samtools_stats and bcftools side by side. Every species-level output
    carries the method in its filename, so the two never collide and a file written by
    an earlier method is never picked up as if the current one had produced it.
    Validation of the value lives in analyze_snp_divergence.smk.
    """
    method = analysis_settings.get("snp_divergence_method", "samtools_stats")
    if method == "both":
        return ["samtools_stats", "bcftools"]
    return [method]


def _multiqc_individual_input(species, individual, references, bcftools_stats=False):
    """MultiQC input files of one individual: its read-module results, then its results
    against each of `references`. Every MultiQC report is built from these blocks.

    bcftools_stats adds the SNP divergence bcftools stats file. Only the per-reference
    species report sets it: in reports spanning several references the same individual
    would appear once per reference under one sample name.
    """
    pipeline = config.get("pipeline", {})
    read_module = pipeline.get("read_module", {})
    reference_module = pipeline.get("reference_module", {})

    file_list = []

    if read_module.get("execute", True) == True:
        taxonomic_screening = read_module.get("taxonomic_screening", {})
        if taxonomic_screening.get("execute", True) == True:
            tools = taxonomic_screening.get("tools", {})
            if tools.get("centrifuge", {}).get("execute", True) == True:
                for sample in get_samples_for_species_individual(species, individual):
                    file_list.append(
                        f"{species}/results/read_module/taxonomic_screening/centrifuge/{individual}/{sample}/{sample}_top10_total_taxa.tsv"
                    )
            if tools.get("ecmsd", {}).get("execute", True) == True:
                file_list += [
                    f"{species}/results/read_module/taxonomic_screening/ecmsd/{individual}_Mito_summary_hits_combined.tsv",
                    f"{species}/results/read_module/taxonomic_screening/ecmsd/{individual}_Mito_calls_status.tsv",
                ]

        # merged reads fastqc
        read_analysis = read_module.get("analysis", {})
        if (
            read_analysis.get("execute", True) == True
            and read_analysis.get("settings", {}).get("multiqc_merged_reads", True)
            == True
        ):
            file_list.append(
                f"{species}/results/read_module/reads_merged/fastqc/{individual}_merged_fastqc.zip"
            )

    if reference_module.get("execute", True) != True:
        return file_list

    analysis = reference_module.get("analysis", {})
    analysis_settings = analysis.get("settings", {})

    for reference in references:
        individual_dir = f"{species}/results/reference_module/{reference}/analytics/individual_level/{individual}"
        custom_content = f"{individual_dir}/multiqc_custom_content"

        if analysis.get("execute", True) == True:
            if analysis_settings.get("preseq_complexitiy_curve", True) == True:
                file_list.append(
                    f"{individual_dir}/preseq/{individual}_{reference}.c_curve.txt"
                )
            if analysis_settings.get("qualimap", True) == True:
                file_list.append(f"{custom_content}/qualimap/{individual}_{reference}")
            if analysis_settings.get("samtools_stats", True) == True:
                file_list.append(
                    f"{individual_dir}/samtools_stats/{individual}_{reference}_final.bam.stats"
                )
            # Only the bcftools method of the SNP divergence check produces a file
            # MultiQC can render. The samtools_stats method reuses the samtools stats
            # file already added above, so it needs nothing here.
            if (
                bcftools_stats
                and analysis_settings.get("snp_divergence_check", False) == True
                and "bcftools" in get_snp_divergence_methods(analysis_settings)
            ):
                file_list.append(
                    f"{individual_dir}/snp_divergence/{individual}_{reference}.bcftools_stats.txt"
                )
            file_list.append(
                f"{custom_content}/{individual}_{reference}_reads_processing_summary.tsv"
            )
            file_list.append(
                f"{custom_content}/{individual}_{reference}_reads_processing_summary_stacked.tsv"
            )
            if analysis_settings.get("coverage_analysis", True) == True:
                file_list.append(
                    f"{custom_content}/{individual}_{reference}_coverage_analysis.tsv"
                )
                file_list.append(
                    f"{custom_content}/{individual}_{reference}_coverage_summary.tsv"
                )

        if reference_module.get("damage_rescaling", {}).get("execute", True) == True:
            mapdamage = f"{custom_content}/mapdamage/{individual}_{reference}"
            file_list.append(f"{mapdamage}/3pGtoA_freq.txt")
            file_list.append(f"{mapdamage}/5pCtoT_freq.txt")
            file_list.append(f"{mapdamage}/lgdistribution.txt")

    return file_list


def _references_for_multiqc(species):
    try:
        # Get all reference for the species
        return get_references_ids_for_species(species)
    except Exception as e:
        # Print error if reference files are missing or inaccessible
        logging.info(e)
        return []


def create_multiqc_bam_individual_input(wildcards):
    """Generate a list of input files for MultiQC report for one individual mapped to one reference."""
    return _multiqc_individual_input(
        wildcards.species, wildcards.individual, [wildcards.reference]
    )


def create_multiqc_reference_input(wildcards):
    """Generate a list of input files for MultiQC report for all individuals of a species mapped to one reference."""

    species = wildcards.species
    reference = wildcards.reference

    file_list = []
    for individual in get_individuals_for_species(species):
        file_list += _multiqc_individual_input(
            species, individual, [reference], bcftools_stats=True
        )

    logger.debug(
        f"MultiQC reference input files for species {species}, reference {reference}: {file_list}"
    )

    return file_list


def create_multiqc_species_individual_input(wildcards):
    """Generate a list of input files for MultiQC report for a given species and its individuals."""

    species = wildcards.species
    file_list = _multiqc_individual_input(
        species, wildcards.individual, _references_for_multiqc(species)
    )

    logger.debug(f"MultiQC input files for species {species}: {file_list}")

    return file_list


def create_multiqc_species_input(wildcards):
    """Generate a list of input files for MultiQC report for a given species and its individuals."""

    species = wildcards.species
    references = _references_for_multiqc(species)

    file_list = []
    for individual in get_individuals_for_species(species):
        file_list += _multiqc_individual_input(species, individual, references)

    logger.debug(f"MultiQC input files for species {species}: {file_list}")

    return file_list


# One file per version_source, so switching it never shows the old source's version.
_ECMSD_VERSION_FILE = f"resources/tool_versions/ecmsd_{_setting('read_module', 'taxonomic_screening', 'tools', 'ecmsd', 'settings', 'version_source', default='conda')}_version.txt"
_REVEAL_VERSION_FILE = f"resources/tool_versions/reveal_{_setting('reveal_module', 'settings', 'version_source', default='conda')}_version.txt"


def create_report_info_input(wildcards):
    """
    Inputs of the report info sections: the version files of the tools in this run, and the
    ECMSD database files (a rebuilt database updates its dates). A tool that is switched off
    gets no key, so its version is never looked up.
    """
    ecmsd_on = (
        _setting("read_module", "execute", default=True) == True
        and _setting("read_module", "taxonomic_screening", "execute", default=True)
        == True
        and _setting(
            "read_module",
            "taxonomic_screening",
            "tools",
            "ecmsd",
            "execute",
            default=True,
        )
        == True
    )
    inputs = {}
    if ecmsd_on:
        inputs["ecmsd_version"] = _ECMSD_VERSION_FILE
        inputs["ecmsd_db"] = [
            os.path.join(_ecmsd_db_folder(), f) for f in _ECMSD_DB_FILES
        ]
    if _setting("reveal_module", "execute", default=True) == True:
        inputs["reveal_version"] = _REVEAL_VERSION_FILE
    return inputs


def create_report_info_files(wildcards):
    """The two report info files of a species, for the MultiQC rules."""
    base = f"{wildcards.species}/results/summary/report_info/{wildcards.species}"
    return [f"{base}_tool_versions_mqc.json", f"{base}_raw_results_mqc.json"]


def create_authenticity_summary_input(wildcards):
    """
    Per-individual files for the authenticity table, grouped by source. A group is listed
    only when another step already makes and keeps that file, so the table never starts a
    job a run without it would skip. Otherwise the group is empty and its columns are NA.
    """
    pipeline = config.get("pipeline", {})
    reference_module = pipeline.get("reference_module", {})
    analysis = reference_module.get("analysis", {})
    analysis_on = analysis.get("execute", True) == True
    settings = analysis.get("settings", {})
    summary_module = pipeline.get("summary_module", {})
    summary_settings = summary_module.get("settings", {})

    # Same switches as the steps that already make each file (see _multiqc_individual_input,
    # analyze_mapdamage_and_rescale_bam and the expected output manager).
    mapdamage_on = reference_module.get("damage_rescaling", {}).get(
        "execute", True
    ) == True or (analysis_on and settings.get("damage_analysis", True) == True)
    # Any MultiQC report that reads the per-individual reference files.
    multiqc_on = (
        settings.get("individual_multiqc", True) == True
        or settings.get("species_multiqc", True) == True
        or (
            summary_module.get("execute", True) == True
            and (
                summary_settings.get("species_multiqc", True) == True
                or summary_settings.get("individual_multiqc", True) == True
            )
        )
    )
    coverage_on = (
        analysis_on
        and settings.get("coverage_analysis", True) == True
        and (settings.get("create_plots", True) == True or multiqc_on)
    )
    # Qualimap runs only for the MultiQC reports. It is the depth and breadth fallback when
    # the coverage table is off, so the table never starts Qualimap on its own.
    qualimap_on = (
        not coverage_on
        and analysis_on
        and settings.get("qualimap", True) == True
        and multiqc_on
    )

    individual_dir = f"{wildcards.species}/results/reference_module/{wildcards.reference}/analytics/individual_level/{{individual}}"
    stem = f"{{individual}}_{wildcards.reference}"
    patterns = {
        "stats": (True, f"{individual_dir}/samtools_stats/{stem}_final.bam.stats"),
        "endogenous": (True, f"{individual_dir}/endogenous/{stem}.endogenous.csv"),
        "dedup": (_dedup_enabled(), f"{individual_dir}/dedup/{stem}_final.dedup.json"),
        "ct5p": (mapdamage_on, f"{individual_dir}/mapdamage/{stem}.5pCtoT_freq.txt"),
        "ga3p": (mapdamage_on, f"{individual_dir}/mapdamage/{stem}.3pGtoA_freq.txt"),
        "lengths": (
            mapdamage_on,
            f"{individual_dir}/mapdamage/{stem}.lgdistribution.txt",
        ),
        "coverage": (
            coverage_on,
            f"{individual_dir}/coverage/{stem}_coverage_analysis.csv",
        ),
        "qualimap": (qualimap_on, f"{individual_dir}/qualimap"),
    }
    individuals = get_individuals_for_species(wildcards.species)
    return {
        group: (
            [pattern.format(individual=individual) for individual in individuals]
            if on
            else []
        )
        for group, (on, pattern) in patterns.items()
    }


def _dedup_cluster_ids(wildcards):
    """
    Number of every contig cluster file 'cluster_{cluster}.bed' written by the
    dedup_create_all_contig_clusters checkpoint for this individual.
    """
    # the checkpoint makes sure the files exist before we glob them
    # for more info see: https://snakemake.readthedocs.io/en/stable/snakefiles/rules.html#data-dependent-conditional-execution
    cluster_folder = checkpoints.dedup_create_all_contig_clusters.get(
        species=wildcards.species,
        reference=wildcards.reference,
        individual=wildcards.individual,
    ).output.cluster_folder

    group_files = glob.glob(os.path.join(cluster_folder, "cluster_*.bed"))
    logger.debug(f"Found {len(group_files)} contig cluster files for deduplication.")

    # "cluster_12.bed" -> 12
    return sorted(
        int(os.path.basename(f)[len("cluster_") : -len(".bed")]) for f in group_files
    )


def dedup_merge_split_bams_input(wildcards):
    """
    Get all dedup BAMs corresponding to the contig cluster files.
    """
    bam_files = [
        f"{wildcards.species}/processed/reference_module/{wildcards.reference}/dedup_cluster/"
        f"{wildcards.individual}/dedup_{cluster}/{wildcards.individual}_{wildcards.reference}_cluster_{cluster}_rmdup.bam"
        for cluster in _dedup_cluster_ids(wildcards)
    ]

    # add unmapped reads bam file to the list of bams to merge
    bam_files.append(
        f"{wildcards.species}/processed/reference_module/{wildcards.reference}/mapped/{wildcards.individual}_{wildcards.reference}_unmapped_reads.bam"
    )

    logger.debug(f"Requesting {len(bam_files)} deduplicated BAM files for merging.")
    logger.debug(f"Deduplicated BAM files: {bam_files}")

    return bam_files


def dedup_merge_split_jsons_input(wildcards):
    """
    Get all DeDup JSON files corresponding to the contig cluster files.
    """
    json_files = [
        f"{wildcards.species}/processed/reference_module/{wildcards.reference}/dedup_cluster/"
        f"{wildcards.individual}/dedup_{cluster}/{wildcards.individual}_{wildcards.reference}_cluster_{cluster}.dedup.json"
        for cluster in _dedup_cluster_ids(wildcards)
    ]

    logger.info(f"Requesting {len(json_files)} DeDup JSON files for MultiQC.")
    logger.debug(f"DeDup JSON files: {json_files}")

    return json_files


def _mapdamage_input_bam(wildcards):
    """BAM that mapDamage reads: the deduplicated one if dedup runs, else the sorted one."""
    stage = "sorted_dedupped" if _dedup_enabled() else "sorted"
    return f"{wildcards.species}/processed/reference_module/{wildcards.reference}/mapped/{wildcards.individual}_{wildcards.reference}_{stage}.bam"


def _mapdamage_split_counting():
    """True unless damage_rescaling.settings.downsample is set: mapDamage then needs the whole BAM."""
    return not _setting(
        "reference_module", "damage_rescaling", "settings", "downsample"
    )


def _mapdamage_reads_dedup_clusters():
    """True when the DeDup cluster BAMs are the mapDamage chunks, so they are never merged for
    mapDamage. Not with dedup keep_bam: the cluster BAMs are temp(), and a later mapDamage run
    (e.g. rescaling switched on afterwards) must use the kept dedup BAM, not redo dedup.
    """
    return _dedup_enabled() and not _setting(
        "reference_module", "deduplication", "settings", "keep_bam", default=False
    )


def _mapdamage_chunk_bam(wildcards):
    """BAM of one mapDamage chunk: the DeDup output of that cluster, or (always for
    'unplaced') the chunk cut from _mapdamage_split_source_bam."""
    if wildcards.chunk != "unplaced" and _mapdamage_reads_dedup_clusters():
        return (
            f"{wildcards.species}/processed/reference_module/{wildcards.reference}/dedup_cluster/"
            f"{wildcards.individual}/dedup_{wildcards.chunk}/{wildcards.individual}_{wildcards.reference}_cluster_{wildcards.chunk}_rmdup.bam"
        )
    return (
        f"{wildcards.species}/processed/reference_module/{wildcards.reference}/analytics/"
        f"{wildcards.individual}/mapdamage/split/{wildcards.individual}_{wildcards.reference}_chunk_{wildcards.chunk}.bam"
    )


def _mapdamage_split_source_bam(wildcards):
    """BAM the mapDamage chunks are cut from: the mapDamage input BAM, or, when the DeDup
    cluster BAMs are the chunks, the sorted BAM (only 'unplaced' is cut then; DeDup never
    sees those reads, so they are the same as in the dedup BAM)."""
    if _mapdamage_reads_dedup_clusters():
        return f"{wildcards.species}/processed/reference_module/{wildcards.reference}/mapped/{wildcards.individual}_{wildcards.reference}_sorted.bam"
    return _mapdamage_input_bam(wildcards)


def mapdamage_chunk_tables_input(wildcards):
    """The three mapDamage count tables of every contig cluster chunk of one individual."""
    return [
        f"{wildcards.species}/processed/reference_module/{wildcards.reference}/analytics/"
        f"{wildcards.individual}/mapdamage/split/{wildcards.individual}_{wildcards.reference}_chunk_{chunk}_counts/{table}.txt"
        for chunk in _dedup_cluster_ids(wildcards)
        for table in ("misincorporation", "dnacomp", "lgdistribution")
    ]


def rescale_merge_chunks_input(wildcards):
    """
    Rescaled BAM of every chunk of one individual: one per dedup contig cluster, plus the
    reads without a contig ('unplaced').
    """
    chunks = [*_dedup_cluster_ids(wildcards), "unplaced"]
    return [
        f"{wildcards.species}/processed/reference_module/{wildcards.reference}/analytics/"
        f"{wildcards.individual}/mapdamage/split/{wildcards.individual}_{wildcards.reference}_chunk_{chunk}_rescaled.bam"
        for chunk in chunks
    ]


def _standardize_reference_extension_to_fa_ref_path(wildcards):
    # Get the list of reference tuples (sanitized_name, full_path)
    # the full_path contains the original file path
    reference_tuples = get_reference_file_list_for_species(wildcards.species)

    # Find the path corresponding to the sanitized reference name
    ref_path = next(
        (path for name, path in reference_tuples if name == wildcards.reference), None
    )

    if ref_path is None:
        raise ValueError(
            f"Reference {wildcards.reference} not found for species {wildcards.species}. "
            f"Available references: {reference_tuples}"
        )

    if not os.path.exists(ref_path):
        raise FileNotFoundError(f"Reference file {ref_path} does not exist.")

    return ref_path


def get_competition_fasta_input(wildcards):
    path = get_competition_fasta_for_species(wildcards.species)
    if not path:
        raise ValueError(
            f"pipeline.reveal_module.mapping.settings.competitive_mapping is true, but no competition "
            f"FASTA was found in '{wildcards.species}/input/reveal_module/competition/' for species "
            f"'{wildcards.species}'. Place exactly one FASTA file there to use competitive mapping."
        )
    return path


def clean_scg_library_name_input(wildcards):
    """
    Return the FASTA path for the SCG library: user-provided if available,
    otherwise the auto-determined path produced by the SCG selector.
    """
    species = wildcards.species
    scg_library = wildcards.scg_library

    # Try user-provided SCG library first
    try:
        scg_library_path = get_scg_library_file_for_species_and_library(
            species, scg_library
        )
        return scg_library_path
    except Exception:
        pass

    # Fall back to auto-determined SCG output
    auto_id = get_effective_scg_library_id_for_species(species)
    if scg_library == auto_id:
        auto_path = f"{species}/results/reveal_module/scg/{species}_relevant_scg.fasta"
        if os.path.exists(auto_path):
            logger.info(
                f"Found SCG library from a previous run for {species} at {auto_path}, reusing it."
            )
        else:
            logger.info(
                f"No SCG library found for {species}, it will be auto-determined."
            )
        return auto_path

    raise ValueError(
        f"No SCG library file could be determined for species {species} and library {scg_library}."
    )


def clean_feature_library_name_input(wildcards):
    """
    Return the full path to the FASTA file for this feature library.
    """
    species = wildcards.species
    feature_library = wildcards.feature_library

    feature_library_path = get_feature_library_file_for_species_and_library(
        species, feature_library
    )

    if not feature_library_path:
        raise ValueError(
            f"No feature library file could be determined for species {species} and library {feature_library}."
        )

    return feature_library_path


def _scg_setting(wildcards, key, default):
    """Return pipeline-level reveal_module.scg_selector.settings.{key}, falling back to default."""
    return _setting("reveal_module", "scg_selector", "settings", key, default=default)


def _get_busco_lineage(wildcards):
    lineage = config.get("species", {}).get(wildcards.species, {}).get("lineage")
    if lineage is None:
        raise ValueError(
            f"BUSCO lineage is required for species '{wildcards.species}' but was not provided. "
            f"Set species.{wildcards.species}.lineage in your config."
        )
    return lineage


# The files ECMSD reads from its database folder (REF, NODES and NAMES in ECMSD.sh). The first one
# sits at the top of the folder: ecmsd_database_setup takes the folder from its path.
_ECMSD_DB_FILES = [
    "mitochondrion_refseq_taxid_masked.fna.gz",
    "NCBI_taxdump/nodes.dmp",
    "NCBI_taxdump/names.dmp",
]
_ECMSD_DEFAULT_DB = "resources/ecmsd_database"


def _ecmsd_db_folder(wildcards=None):
    return (
        _setting(
            "read_module",
            "taxonomic_screening",
            "tools",
            "ecmsd",
            "settings",
            "database",
        )
        or _ECMSD_DEFAULT_DB
    )


def _ecmsd_database_input(wildcards):
    files = [os.path.join(_ecmsd_db_folder(), f) for f in _ECMSD_DB_FILES]
    # Snakemake only checks that a file exists, and ECMSD skips build steps whose file exists.
    empty = [f for f in files if os.path.isfile(f) and os.path.getsize(f) == 0]
    if empty:
        raise ValueError(
            f"ECMSD database file(s) are empty, probably left by an interrupted build: {', '.join(empty)}. "
            "Delete them and run again: pastForward then rebuilds the missing files."
        )
    # ancient(): newer database files alone do not rerun finished samples.
    return [ancient(f) for f in files]


# Always passes --seq-length (default 12) and both rescale lengths (default: the seq length), as mapDamage would use them.
# Unset or null = default. A rescale length of 0 is passed on: mapDamage then rescales nothing at that end.
def _mapdamage_extra():
    def get(key, default=None):
        value = _setting("reference_module", "damage_rescaling", "settings", key)
        return default if value is None else value

    seq_length = get("rescale_seqlength", 12)
    parts = []
    if get("downsample", 0):
        parts.append(f"--downsample {get('downsample')}")
    parts.append(f"--seq-length {seq_length}")
    for key, flag in (
        ("rescale_length_5p", "--rescale-length-5p"),
        ("rescale_length_3p", "--rescale-length-3p"),
    ):
        length = get(key, seq_length)
        # mapDamage stops with an error when a rescale length is longer than --seq-length
        if length > seq_length:
            raise ValueError(
                f"damage_rescaling.settings.{key} ({length}) must not exceed rescale_seqlength ({seq_length})."
            )
        parts.append(f"{flag} {length}")
    return " ".join(parts)


def _bam_filter_extra(remove_unmapped=False):
    min_mapq = _setting(
        "reference_module", "bam_filtering", "settings", "min_mapq", default=0
    )
    min_len = _setting(
        "reference_module", "bam_filtering", "settings", "min_read_length", default=0
    )
    flags = ["-F 4"] if remove_unmapped else []
    if min_mapq:
        flags.append(f"-q {min_mapq}")
    if min_len:
        flags.append(f"-e 'length(seq)>={min_len}'")
    return " ".join(flags)
