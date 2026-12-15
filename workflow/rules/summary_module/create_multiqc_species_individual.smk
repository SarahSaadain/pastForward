import textwrap


####################################################
# Snakemake rules
####################################################
rule create_multiqc_species_individual:
    input:
        create_multiqc_species_individual_input,
        report_info=create_report_info_files,
        config="{species}/results/summary/individual_level/{individual}/{individual}_multiqc_config.yaml",
    output:
        "{species}/results/summary/individual_level/{individual}_multiqc.html",
        directory(
            "{species}/results/summary/individual_level/{individual}/multiqc_data"
        ),
    log:
        "{species}/results/summary/individual_level/{individual}/multiqc.log",
    params:
        extra="--verbose",  # Optional: extra parameters for multiqc.
        use_input_files_only=True,
    wrapper:
        f"{WRAPPER_VERSION}/bio/multiqc"


rule create_multiqc_species_individual_config:
    output:
        "{species}/results/summary/individual_level/{individual}/{individual}_multiqc_config.yaml",
    log:
        "{species}/results/summary/individual_level/{individual}/{individual}_multiqc_config.log",
    conda:
        "../../envs/python_and_r.yaml"
    params:
        # Spans all references: sample names keep the reference so results do not overwrite each other.
        references=lambda wildcards: _references_for_multiqc(wildcards.species),
    script:
        "../../scripts/summary_module/create_multiqc_species_individual_script_create_multiqc_species_individual_config.py"
