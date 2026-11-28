# Sourced by the integration scripts. Keeps the snakemake of the current env if there is one.
# Otherwise activates the first conda env that has snakemake: $PF_SNAKEMAKE_ENV, pastforward, snakemake.
if ! command -v snakemake >/dev/null; then
  command -v conda >/dev/null || { echo "ERROR: no snakemake on PATH and no conda" >&2; exit 2; }
  source "$(conda info --base)/etc/profile.d/conda.sh"
  for _env in ${PF_SNAKEMAKE_ENV:-} pastforward snakemake; do
    # Activate, not PATH-prepend: a prepended env bin stays first inside every job env.
    conda activate "$_env" 2>/dev/null && command -v snakemake >/dev/null && break
  done
  command -v snakemake >/dev/null || { echo "ERROR: no snakemake in current env, pastforward or snakemake" >&2; exit 2; }
fi
